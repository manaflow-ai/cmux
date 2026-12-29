#!/usr/bin/env python3
"""One live, per-label rule for macOS CI pool placement.

Load comes from two reads made once per pick: the organization's runners
(online, busy) and the queue janitor's pool snapshot (`macos-pool-load`, the
queued, running and reserved jobs per label; pr_runner_pool.GitHub.snapshot).
GitHub has no repository-wide job listing, so the snapshot is the only queue
source.

An owned class pool (glaeda-<class>-xcode-<version>) shares its machines with
its root, side and gui labels, so its free runners are its idle online runners
less every job queued on any label of that family. Owned pools are tried in
RUN_CLASSES order (std, then light). Without a runners read no owned pool is
eligible: CI_OWNED_POOL_SLOTS alone says nothing about load, and a run queued on
a busy mini waits for the rescue (two rounds of CI_PR_POOL_QUEUE_ROUNDS).

A run placed on an owned pool names a Blacksmith `retry_runner`, the pool
github-actions[bot]'s rescue attempt 3 moves its jobs to (ci-macos.yml).

Admission by expected wait (cmuxterm-hq#16113 step 3): an owned pool the
overflow probe's verdict in RUNNER_POOLS `_admission` (scripts/ci/expected_wait.py)
calls saturated, (queued + running) / runners x p50 run time over 5 minutes, is
skipped and the run takes the next rung. Only a verdict at most VERDICT_MAX_MINUTES
old counts; none, a stale one or an unreadable RUNNER_POOLS changes nothing.
Nightly and promote runs never skip (they never take Blacksmith).
"""

from __future__ import annotations

import argparse
import concurrent.futures
import dataclasses
import json
import math
import os
import re
import sys
import threading
import urllib.request

_STDLIB_URLOPEN = urllib.request.urlopen
_HTTP_POOL = None
_HTTP_POOL_LOCK = threading.Lock()


def _http_pool():
    global _HTTP_POOL
    if _HTTP_POOL is None:
        with _HTTP_POOL_LOCK:
            if _HTTP_POOL is None:
                try:
                    ci_dir = os.path.dirname(os.path.abspath(__file__))
                    if ci_dir not in sys.path:
                        sys.path.insert(0, ci_dir)
                    import deadline_http  # noqa: PLC0415
                    _HTTP_POOL = deadline_http.ConnectionPool(max_per_host=4)
                except ImportError:
                    return None
    return _HTTP_POOL
from typing import Any, Mapping, Sequence

BLACKSMITH = ("blacksmith-12vcpu-macos-26", "blacksmith-6vcpu-macos-26", "blacksmith-6vcpu-macos-15")
CAPACITY = dict(zip(BLACKSMITH, (5, 10, 10)))
# Public alias retained for callers and table-driven tests.
BLACKSMITH_CAPACITY = CAPACITY
XCODE_VERSION_PATTERN = r"[0-9]+(?:\.[0-9]+)*"

# One declaration consumed by the picker and by Glaeda's admission hook.  The
# queue snapshot may include queued jobs by band; a started job is represented
# by ``running`` and is never a preemption candidate.
PRIORITY_NIGHTLY = "nightly"
PRIORITY_PROMOTE = "promote"
PRIORITY_PR = "pr"
PRIORITY_DEV = "dev"
PRIORITY_SIDE_JOB = "side-job"
PRIORITY_BANDS = (PRIORITY_NIGHTLY, PRIORITY_PROMOTE, PRIORITY_PR, PRIORITY_DEV, PRIORITY_SIDE_JOB)
PRIORITY_RANK = {band: rank for rank, band in enumerate(PRIORITY_BANDS)}
PRIORITY_QUOTA = {
    PRIORITY_NIGHTLY: 1.0,
    PRIORITY_PROMOTE: 1.0,
    PRIORITY_PR: 1.0,
    PRIORITY_DEV: 0.25,
    PRIORITY_SIDE_JOB: 0.25,
}


def priority_quota(band: str, capacity: int) -> int:
    """The declared number of queued slots a band may claim on one pool."""
    share = PRIORITY_QUOTA.get(band, PRIORITY_QUOTA[PRIORITY_SIDE_JOB])
    return max(1, min(max(0, int(capacity)), int(math.ceil(max(0, capacity) * share))))


def priority_band(*, explicit: str = "", workflow: str = "", job: str = "",
                  event: str = "") -> str:
    """Classify a picker request without requiring a GitHub read."""
    if explicit in PRIORITY_RANK:
        return explicit
    if job == "release-compile" or "promote" in job.lower():
        return PRIORITY_PROMOTE
    if event == "pull_request" or event == "pull_request_target" or "pull_request" in workflow:
        return PRIORITY_PR
    if "nightly" in workflow.lower() or event == "schedule":
        return PRIORITY_NIGHTLY
    if "dev" in workflow.lower() or "daily" in workflow.lower():
        return PRIORITY_DEV
    return PRIORITY_SIDE_JOB


def preemptible_queued(queued: Mapping[str, int], incoming: str) -> tuple[str, ...]:
    """Return lower-priority queued bands an incoming band may preempt.

    The picker only returns queue metadata; cancellation is performed by the
    queue reconciler.  ``running`` is intentionally not accepted here, so a
    started job can never be selected for preemption.
    """
    rank = PRIORITY_RANK.get(incoming)
    if rank is None:
        return ()
    return tuple(band for band in PRIORITY_BANDS if PRIORITY_RANK[band] > rank and int(queued.get(band, 0)) > 0)
# The optional namespace keeps pools from different fleets separate.  AWS
# runners use glaeda-aws-<class>-xcode-<version>; the unnamespaced labels are
# the owned Mac minis.
OWNED = re.compile(rf"^glaeda-(?:(?P<namespace>aws)-)?(?:std|light|xl)-xcode-{XCODE_VERSION_PATTERN}$")
RESERVED = re.compile(r"(?:release|nightly)", re.IGNORECASE)
# blacksmith_stalled(): a Blacksmith label whose oldest queued job has waited this long has had no
# job start on it since (its queue is first in, first out), so it has no free slot whatever its
# running count says. 2026-10-27: blacksmith-12vcpu-macos-26 had 44 jobs queued (oldest 396 min)
# and 0 running, so it read as 5 free slots, and nightly 40452273751's verify jobs went there.
BLACKSMITH_STALL_MINUTES = 10
# An expected-wait verdict older than this (the probe runs every 10 minutes) decides nothing.
VERDICT_MAX_MINUTES = 30
# Bands an admission verdict never moves off an owned pool: the nightly and promote paths never use Blacksmith.
ADMISSION_EXEMPT_BANDS = frozenset({PRIORITY_NIGHTLY, PRIORITY_PROMOTE})
# Owned classes in preference order, as pr_runner_pool.RUN_CLASSES.
RUN_CLASSES = ("std", "light", "xl")
# glaeda-[root-|side-|gui-]<class>-xcode-<version>: one family of labels on the same machines.
XCODE_VERSION = re.compile(r"(?:^|/)Xcode_(?P<version>[0-9]+(?:\.[0-9]+)*)\.app(?:/|$)")
# The org-wide fallback read (LiveState.runners(), only when the glaeda-minis group is unreadable):
# 2,862 org runners on 2026-10-27 held the minis past page 10, so read up to 5,000.
MAX_RUNNER_PAGES = 50
OWNED_FAMILY = re.compile(
    rf"^glaeda-(?:(?P<namespace>aws)-)?(?:root-|side-|gui-|session-)?"
    rf"(?P<class>std|light|xl)-xcode-(?P<version>{XCODE_VERSION_PATTERN})$"
)


def owned_family(label: str) -> str:
    """Return a namespace-qualified family key for any owned label."""
    match = OWNED_FAMILY.fullmatch(label or "")
    if not match:
        return ""
    namespace = f"{match.group('namespace')}-" if match.group("namespace") else ""
    return f"{namespace}{match.group('class')}-xcode-{match.group('version')}"


def _version_key(version: str) -> tuple[int, ...]:
    """Compare dotted Xcode versions numerically, ignoring trailing zeroes."""
    parts = [int(part) for part in version.split(".")]
    while len(parts) > 1 and parts[-1] == 0:
        parts.pop()
    return tuple(parts)


def owned_order(label: str) -> tuple[object, ...]:
    """Sort owned pools by class, numeric Xcode version, then namespace.

    Class preference remains the first key.  A missing namespace is the local
    mini fleet and sorts before the explicit ``aws`` namespace when versions
    match; the namespace and full label keep ties deterministic.
    """
    match = OWNED_FAMILY.fullmatch(label or "")
    if not match:
        return (len(RUN_CLASSES), (), 1, "", label)
    owned_class = match.group("class")
    namespace = match.group("namespace") or ""
    return (
        RUN_CLASSES.index(owned_class) if owned_class in RUN_CLASSES else len(RUN_CLASSES),
        _version_key(match.group("version")),
        0 if not namespace else 1,
        namespace,
        label,
    )


def owned_matches_xcode(label: str, xcode_app: str) -> bool:
    """Whether an owned label belongs to the configured PR Xcode lane."""
    family = owned_family(label)
    version = XCODE_VERSION.search(xcode_app or "")
    return bool(family and version and family.endswith(f"-xcode-{version.group('version')}"))

def owned_xcode_app(label: str, configured: str) -> str:
    """Return the toolchain path matching an owned label's embedded version."""
    match = OWNED_FAMILY.fullmatch(label or "")
    if not match:
        return configured
    version = match.group("version")
    configured_match = re.search(r"/Xcode_([0-9]+(?:\.[0-9]+)*)\.app(?:/|$)", configured or "")
    if configured_match and _version_key(configured_match.group(1)) == _version_key(version):
        return configured
    return f"/Applications/Xcode_{version}.app"


@dataclasses.dataclass(frozen=True)
class Pool:
    label: str
    capacity: int
    running: int = 0
    queued: int = 0
    free: int | None = None
    reserved: int = 0
    xcode_app: str = ""
    # A Blacksmith label whose queue is not moving (blacksmith_stalled()): it has no free slot.
    stalled: bool = False
    # Counts of queued jobs by declared priority band. Running jobs remain in
    # ``running`` and are never candidates for preemption.
    queued_bands: Mapping[str, int] = dataclasses.field(default_factory=dict)

    @property
    def available(self) -> int:
        if self.stalled:
            return 0
        return max(0, self.capacity - self.running if self.free is None else self.free)

    @property
    def unreserved_available(self) -> int:
        """Slots a new run can use without delaying queued release/nightly jobs: none while any is queued here.

        A reservation holds the whole label, not one slot: subtracting the reserved count left a label with ten
        slots and one queued app FFI release build open to pull request runs, which then queued ahead of the
        build as before (2026-11-10, run 42833220418 waited 66 minutes on blacksmith-6vcpu-macos-26)."""
        return 0 if self.reserved > 0 else self.available


@dataclasses.dataclass(frozen=True)
class State:
    jobs: int
    owned: tuple[Pool, ...] = ()
    blacksmith: tuple[Pool, ...] = ()
    fork: bool = False
    owned_enabled: bool = False
    overflow_enabled: bool = True
    fallback: str = BLACKSMITH[1]
    gui_required: bool = False
    band: str = PRIORITY_SIDE_JOB
    # Owned labels whose expected wait is over the admission target (saturated_labels()).
    saturated: frozenset[str] = frozenset()


@dataclasses.dataclass(frozen=True)
class Choice:
    label: str = ""
    reason: str = "routing disabled"
    xcode_app: str = ""
    owned: bool = False
    blocked: bool = False
    # For an owned pick: the Blacksmith pool rescue attempt 3 moves its jobs to.
    retry_label: str = ""
    # For a run that overflows to the 6vcpu macOS 26 pool: a free 12vcpu slot
    # for its compile admission, the job every other one waits on.
    admission_label: str = ""
    # Lower-priority queued bands the queue reconciler may preempt. Started
    # jobs are never returned here.
    preempted: tuple[str, ...] = ()


def pick(state: State | Mapping[str, Any]) -> Choice:
    """Choose from a fully observed state. This function has no side effects."""
    if not isinstance(state, State):
        state = State(
            jobs=int(state.get("jobs", 0)),
            owned=tuple(_pool(item) for item in state.get("owned", ())),
            blacksmith=tuple(_pool(item) for item in state.get("blacksmith", ())),
            fork=bool(state.get("fork", False)), owned_enabled=bool(state.get("owned_enabled", False)),
            overflow_enabled=bool(state.get("overflow_enabled", True)), fallback=str(state.get("fallback", BLACKSMITH[1])),
            gui_required=bool(state.get("gui_required", False)),
            band=priority_band(explicit=str(state.get("band", state.get("priority_band", ""))),
                               workflow=str(state.get("workflow", "")), job=str(state.get("job", "")),
                               event=str(state.get("event", ""))),
        )
    if state.jobs <= 0:
        return Choice(state.fallback, "no macOS jobs")

    def fits(pool: Pool) -> bool:
        return pool.unreserved_available >= state.jobs

    blacksmith = _pick_blacksmith(state)
    if state.owned_enabled and not state.fork:
        # The retry pool must carry the owned label's Xcode (the lane's pin):
        # only the Blacksmith pools that keep the lane's own pin qualify.
        for pool in sorted(state.owned, key=lambda pool: owned_order(pool.label)):
            # AWS is deliberately compile-only until its console login is
            # reliable. Keep GUI suites on a pool that advertises a GUI token.
            if state.gui_required and _owned_namespace(pool.label) == "aws":
                continue
            if pool.label in state.saturated and state.band not in ADMISSION_EXEMPT_BANDS:
                continue
            if fits(pool):
                retry = _retry_label(state, pool)
                return Choice(pool.label, "owned label has enough free runners now, its queue counted",
                              pool.xcode_app, True, retry_label=retry,
                              preempted=preemptible_queued(pool.queued_bands, state.band))
    choice = _borrow_large_for_admission(state, blacksmith)
    selected = next((pool for pool in state.blacksmith if pool.label == choice.label), None)
    if selected is not None:
        choice = dataclasses.replace(choice, preempted=preemptible_queued(selected.queued_bands, state.band))
    return choice


def _borrow_large_for_admission(state: State, choice: Choice) -> Choice:
    """Compile an overflow run on 12vcpu when one slot is free there.

    12vcpu takes a whole run only when every job of it fits, so most runs
    overflow to 6vcpu, compile included (about 18 min, against about 10). The
    compile is one job and its product runs anywhere on the same image, so it
    alone takes a free 12vcpu slot; the other jobs stay on the chosen pool.
    """
    large, small = BLACKSMITH[0], BLACKSMITH[1]
    if state.fork or choice.blocked or choice.label != small:
        return choice
    pool = next((pool for pool in state.blacksmith if pool.label == large), None)
    if pool is None or pool.xcode_app or pool.unreserved_available < 1:
        return choice
    return dataclasses.replace(choice, admission_label=large)


def _owned_namespace(label: str) -> str:
    """Return an owned pool's namespace, or an empty string for the minis."""
    match = OWNED_FAMILY.fullmatch(label or "")
    return match.group("namespace") or "" if match else ""


def _xcode_version(path: str) -> tuple[int, ...]:
    """Extract an Xcode app version for matching a retry image."""
    match = re.search(r"/Xcode_([0-9]+(?:\.[0-9]+)*)\.app(?:/|$)", path or "")
    return _version_key(match.group(1)) if match else ()


def _retry_label(state: State, owned: Pool) -> str:
    """Choose a Blacksmith rescue image with the owned pool's Xcode when known."""
    wanted = _xcode_version(owned.xcode_app)
    if wanted:
        matching = tuple(pool for pool in state.blacksmith if _xcode_version(pool.xcode_app) == wanted)
        if matching:
            lane = _pick_blacksmith(dataclasses.replace(state, blacksmith=matching))
            return lane.label if lane.label and not lane.blocked else state.fallback
    lane = _pick_blacksmith(dataclasses.replace(
        state, blacksmith=tuple(pool for pool in state.blacksmith if not pool.xcode_app)))
    return lane.label if lane.label and not lane.blocked else state.fallback


def _pick_blacksmith(state: State) -> Choice:
    """Choose the least-loaded configured Blacksmith fallback pool."""
    if not state.overflow_enabled:
        return Choice(state.fallback, "Blacksmith overflow disabled")
    pools = {pool.label: pool for pool in state.blacksmith}
    eligible = [pools[label] for label in BLACKSMITH if label in pools]
    for pool in eligible:
        if pool.unreserved_available >= state.jobs:
            return Choice(pool.label, "first Blacksmith label with enough free slots", pool.xcode_app)
    # A stalled or dead label (Pool.stalled) is the last resort: least loaded among the moving ones first. This
    # comes before the reservation filter so that, with every moving label held, a run queues on a held moving
    # label rather than on a dead one.
    eligible = [pool for pool in eligible if not pool.stalled] or eligible
    # A label holding queued release, nightly or app FFI release work is never the overflow either: the
    # least-loaded choice below used to ignore the reservation. Only when every moving label is held does a run
    # queue on one, as it would on any full label.
    eligible = [pool for pool in eligible if pool.reserved == 0] or eligible
    if eligible:
        winner = min(eligible, key=lambda pool: ((pool.queued + pool.running) / max(1, pool.capacity),
                                                  BLACKSMITH.index(pool.label)))
        return Choice(winner.label, "lowest (queued + running) / per-label cap", winner.xcode_app)
    return Choice(state.fallback, "no Blacksmith pool in the snapshot", blocked=True)


def _pool(item: Pool | Mapping[str, Any]) -> Pool:
    """Normalize a serialized pool entry into the immutable pool model."""
    if isinstance(item, Pool):
        return item
    queued_bands = item.get("queued_bands", {})
    if not isinstance(queued_bands, Mapping):
        queued_bands = {}
    return Pool(str(item["label"]), int(item.get("capacity", 0)), int(item.get("running", 0)),
                int(item.get("queued", 0)), None if item.get("free") is None else int(item["free"]),
                int(item.get("reserved", 0)), str(item.get("xcode_app", "")), bool(item.get("stalled", False)),
                {str(key): max(0, int(value)) for key, value in queued_bands.items()
                 if str(key) in PRIORITY_RANK})


class LiveState:
    """Read runners and active jobs; callers perform this once for one pick."""

    def __init__(self, token: str, repository: str):
        self.token = token
        self.repository = repository
        self.headers = {"Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                        "User-Agent": "cmux-simple-pool-picker"}

    def _get(self, path: str) -> Any:
        request = urllib.request.Request(f"https://api.github.com{path}", headers=self.headers)
        opener = urllib.request.urlopen
        pool = _http_pool() if opener is _STDLIB_URLOPEN else None
        if pool is not None:
            _, raw, _ = pool.request(request, 15, raise_errors=True)
            return json.loads(raw)
        with opener(request, timeout=15) as response:
            return json.load(response)

    def runners(self) -> list[Mapping[str, Any]]:
        """The repository's runners and the org's glaeda-minis group, as pr_runner_pool reads them.

        The org-wide listing below is only the fallback: with 2,862 org runners on 2026-10-27 its
        MAX_RUNNER_PAGES pages held none of the minis, so every owned pool read as offline and an
        owned-first pick (nightly 40452273751's verify jobs) went to a stalled Blacksmith queue.
        """
        try:
            return self._group_runners()
        except Exception as error:  # noqa: BLE001 - the org-wide pages below may still hold them
            print(f"::warning title=live runner state::{error}; reading the org-wide runner list", file=sys.stderr)
        owner = self.repository.split("/", 1)[0]
        # The routing runners can sit behind several pages, so read all pages
        # that can contain the current fleet while keeping the API usage bounded.
        first = self._get(f"/orgs/{owner}/actions/runners?per_page=100&page=1")
        batch = first.get("runners") or []
        runners: list[Mapping[str, Any]] = list(batch)
        if len(batch) < 100 or MAX_RUNNER_PAGES <= 1:
            return runners
        total_raw = first.get("total_count")
        if isinstance(total_raw, int) and total_raw > 100:
            last_page = min(MAX_RUNNER_PAGES, math.ceil(total_raw / 100))
            pages = list(range(2, last_page + 1))
            if pages:
                with concurrent.futures.ThreadPoolExecutor(max_workers=min(4, len(pages))) as pool:
                    for payload in pool.map(
                        lambda page: self._get(f"/orgs/{owner}/actions/runners?per_page=100&page={page}"),
                        pages,
                    ):
                        runners.extend(payload.get("runners") or [])
            return runners
        for page in range(2, MAX_RUNNER_PAGES + 1):
            batch = self._get(f"/orgs/{owner}/actions/runners?per_page=100&page={page}").get("runners") or []
            runners.extend(batch)
            if len(batch) < 100:
                break
        return runners

    def _group_runners(self) -> list[Mapping[str, Any]]:
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import pr_runner_pool

        return pr_runner_pool.GitHub(self.token, self.repository).runners()

    def snapshot(self) -> Mapping[str, Any] | None:
        """The queue janitor's newest trusted pool snapshot, or None when missing or stale (two API calls)."""
        sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
        import datetime as dt

        import pr_runner_pool

        now = dt.datetime.now(dt.timezone.utc)
        snapshot = pr_runner_pool.GitHub(self.token, self.repository).snapshot(now=now)
        if snapshot is None or pr_runner_pool.snapshot_problem(snapshot, now):
            return None
        return snapshot


def routable_xcode_app(xcode_app: str, raw_slots: str | None) -> tuple[str, str]:
    """Keep the configured Xcode pin until a receipt-backed pool advertises it.

    Rewriting a 27.2 pin to a 26.6 pool lets a job build with the wrong Xcode. The repository-variable
    check reports the same mismatch before the pin rollout.
    """
    configured = XCODE_VERSION.search(xcode_app or "")
    if not configured:
        return xcode_app, ""
    machines: dict[str, int] = {}
    for label, count in _slots(raw_slots).items():
        match = OWNED_FAMILY.fullmatch(label)
        if match:
            version = match.group("version")
            machines[version] = machines.get(version, 0) + count
    wanted = _version_key(configured.group("version"))
    if not machines or any(_version_key(version) == wanted for version in machines):
        return xcode_app, ""
    versions = ", ".join(sorted(machines, key=_version_key))
    return xcode_app, (f"xcode-pin-missing: CMUX_CI_XCODE_APP_PR pins Xcode {configured.group('version')}, "
                      f"but CI_OWNED_POOL_SLOTS names receipt-backed pools only for Xcode {versions}; no owned "
                      "runner is eligible until the class receipts and pool labels move")


def _slots(raw: str | None) -> dict[str, int]:
    """Parse positive, valid owned-pool capacities from CI configuration."""
    try:
        data = json.loads(raw or "{}")
    except (TypeError, ValueError):
        return {}
    if not isinstance(data, dict):
        return {}
    result: dict[str, int] = {}
    for label, count in data.items():
        try:
            count = int(count)
        except (TypeError, ValueError):
            continue
        if OWNED.fullmatch(str(label)) and count > 0:
            result[str(label)] = count
    return result


def observe(*, token: str, repository: str, jobs: int, env: Mapping[str, str], fork: bool,
            read_runners: bool = True) -> State:
    """Read live runner and queue state once, degrading safely when unavailable.

    A run with no macOS jobs reads nothing: pick() answers it from the fallback
    alone. `read_runners=False` skips the org runners listing, which needs a
    token with the organization runners permission (GITHUB_TOKEN always gets a
    403 there); the owned pools are then skipped, as after that 403.
    """
    fallback = (env.get("MACOS_RUNNER_PR") or BLACKSMITH[1]).strip() or BLACKSMITH[1]
    enabled = (env.get("CI_PR_POOL_OWNED") or "").strip() == "1"
    runners: list[Mapping[str, Any]] | None = None
    snapshot: Mapping[str, Any] | None = None
    if jobs > 0 and token and repository:
        api = LiveState(token, repository)

        def _read_runners() -> list[Mapping[str, Any]] | None:
            try:
                return api.runners()
            except Exception as error:  # noqa: BLE001 - owned pools are then skipped
                print(f"::warning title=live runner state::{error}; owned pools skipped", file=sys.stderr)
                return None

        def _read_snapshot() -> Mapping[str, Any] | None:
            try:
                return api.snapshot()
            except Exception as error:  # noqa: BLE001 - queues then read as unknown (empty)
                print(f"::warning title=pool snapshot::{error}", file=sys.stderr)
                return None

        if read_runners:
            with concurrent.futures.ThreadPoolExecutor(max_workers=2) as pool:
                runners_fut = pool.submit(_read_runners)
                snapshot_fut = pool.submit(_read_snapshot)
                runners = runners_fut.result()
                snapshot = snapshot_fut.result()
        else:
            print("::notice title=live runner state::no routing token; owned pools skipped", file=sys.stderr)
            snapshot = _read_snapshot()
    return state_from(jobs=jobs, env=env, fork=fork, runners=runners, snapshot=snapshot,
                      fallback=fallback, owned_enabled=enabled)


def state_from(*, jobs: int, env: Mapping[str, str], fork: bool, runners: Sequence[Mapping[str, Any]] | None,
               snapshot: Mapping[str, Any] | None, fallback: str, owned_enabled: bool) -> State:
    """The pick's input from one runners read (None: failed) and one janitor snapshot (None: missing or stale)."""
    pools = (snapshot or {}).get("pools") or {}
    if not isinstance(pools, Mapping):
        pools = {}

    def count(label: str, key: str) -> int:
        entry = pools.get(label) or {}
        try:
            return max(0, int(entry.get(key, 0))) if isinstance(entry, Mapping) else 0
        except (TypeError, ValueError):
            return 0

    owned: list[Pool] = []
    if runners is not None:
        xcode_app, drift = routable_xcode_app(env.get("CMUX_CI_XCODE_APP_PR", ""), env.get("CI_OWNED_POOL_SLOTS"))
        if drift:
            print(f"::warning title=CMUX_CI_XCODE_APP_PR::{drift}", file=sys.stderr)
        labels = {label for label in _slots(env.get("CI_OWNED_POOL_SLOTS"))
                  if owned_matches_xcode(label, xcode_app)}
        # Only the configured class pools: a runner can carry an owned-looking
        # label (the aws Macs' glaeda-std-xcode-26.3, five runners per Mac)
        # that is not a pool PR compiles should land on.
        # A runner may carry an owned-looking label for another fleet.  Only
        # labels explicitly listed in CI_OWNED_POOL_SLOTS are candidates.
        for label in sorted(labels, key=owned_order):
            online = [runner for runner in runners if runner.get("status") == "online"
                      and any(item.get("name") == label for item in runner.get("labels", ()))]
            idle = sum(not bool(runner.get("busy")) for runner in online)
            # Every job queued on this family waits for the same machines.
            family = owned_family(label)
            queued = sum(count(name, "queued") for name in pools if owned_family(str(name)) == family)
            free = max(0, idle - queued)
            owned_entry = pools.get(label) if isinstance(pools, Mapping) else {}
            queued_bands = owned_entry.get("queued_bands", {}) if isinstance(owned_entry, Mapping) else {}
            owned.append(Pool(label, len(online), len(online) - idle, queued, free=free,
                               xcode_app=owned_xcode_app(label, xcode_app),
                               queued_bands=queued_bands if isinstance(queued_bands, Mapping) else {}))
    age = snapshot_age(snapshot)
    gone = dead_macos_26(snapshot)
    counts = {label: {"running": count(label, "running"), "queued": count(label, "queued"),
                      "reserved": count(label, "reserved_queued"),
                      "stalled": blacksmith_stalled(count(label, "queued"), count(label, "oldest_queued_minutes"), age)
                      or label in gone or large_backed_up(label, count(label, "queued"))}
              for label in BLACKSMITH}
    blacksmith = tuple(Pool(label, CAPACITY[label], **counts[label],
                            xcode_app=env.get("CMUX_CI_XCODE_APP_MACOS_15", "") if label == BLACKSMITH[2] else "",
                            queued_bands=((pools.get(label) or {}).get("queued_bands", {})
                                          if isinstance(pools.get(label) or {}, Mapping) else {}))
                       for label in BLACKSMITH)
    band = priority_band(explicit=env.get("CI_PRIORITY_BAND", ""),
                         workflow=env.get("GITHUB_WORKFLOW", ""), job=env.get("GITHUB_JOB", ""),
                         event=env.get("GITHUB_EVENT_NAME", ""))
    return State(jobs, tuple(owned), blacksmith, fork, owned_enabled,
                 (env.get("CI_PR_POOL_OVERFLOW") or "1") != "0", fallback,
                 gui_required=(env.get("CMUX_CI_GUI_REQUIRED") == "true"
                               or env.get("RUN_FULL_SUITE") == "true" or env.get("RUN_UNIT_SUITE") == "true"),
                 band=band, saturated=saturated_labels(env.get("RUNNER_POOLS")))


def saturated_labels(raw: str | None, now: Any = None) -> frozenset[str]:
    """The labels RUNNER_POOLS' `_admission` verdict calls saturated, when it is at most VERDICT_MAX_MINUTES old.

    Missing, malformed, undated, stale or future verdicts name none: the pick is as it was without one."""
    import datetime as dt

    try:
        value = json.loads(raw or "{}")
    except (TypeError, ValueError):
        return frozenset()
    verdict = value.get("_admission") if isinstance(value, dict) else None
    if not isinstance(verdict, dict) or not isinstance(verdict.get("pools"), dict):
        return frozenset()
    try:
        at = dt.datetime.fromisoformat(str(verdict.get("at") or "").replace("Z", "+00:00"))
    except ValueError:
        return frozenset()
    now = now or dt.datetime.now(dt.timezone.utc)
    if at.tzinfo is None or not (now - dt.timedelta(minutes=VERDICT_MAX_MINUTES) <= at <= now + dt.timedelta(minutes=1)):
        return frozenset()
    return frozenset(label for label, entry in verdict["pools"].items()
                     if isinstance(label, str) and isinstance(entry, dict) and entry.get("saturated") is True)


def snapshot_age(snapshot: Mapping[str, Any] | None) -> float:
    """The janitor snapshot's age in minutes (0 when unknown)."""
    import datetime as dt

    try:
        generated = dt.datetime.fromisoformat(str((snapshot or {}).get("generated_at") or "").replace("Z", "+00:00"))
    except ValueError:
        return 0.0
    if generated.tzinfo is None:
        return 0.0
    return max(0.0, (dt.datetime.now(dt.timezone.utc) - generated).total_seconds() / 60)


# blacksmith_dead(): a Blacksmith label that ran nothing and started no job for this long before the
# snapshot was made is dead, not just busy. blacksmith-12vcpu-macos-26 started no job from 2026-10-28
# 20:32Z on and again from about 2026-10-29 19:40Z (2026-10-30 18:37Z snapshot: 180 queued, oldest
# 1399 min, none running, absent from label_started), while blacksmith-6vcpu-macos-26, stalled by the
# queue rule too (77 queued, oldest 552 min), ran 5 and started one at 18:39Z.
BLACKSMITH_DEAD_MINUTES = 60
# A snapshot too old for the stall rule still proves a label dead for this long: the label it saw dead
# for an hour was not revived by the time a later pick reads it in most cases, and a wrong call only
# keeps a job on the label that last showed life.
BLACKSMITH_DEAD_EVIDENCE_MINUTES = 6 * 60


def blacksmith_dead(snapshot: Mapping[str, Any] | None, label: str, now: Any = None) -> bool:
    """Whether the queue janitor's snapshot shows `label` dead: nothing running on it, and no runner took a job
    asking for it in the BLACKSMITH_DEAD_MINUTES before the snapshot was made (its `label_started` map; a label it
    does not list started nothing among the in-flight runs). The snapshot is the `macos-pool-load` artifact of
    ci-queue-janitor.yml, a scheduled workflow, so it is written by the default branch's queue_janitor.py, whose
    label_started() fills that map (this branch's copy of the janitor is not the one that runs; the 2026-10-30
    18:37Z artifact of run 41108466754 on main carries it).

    The stall rule alone cannot tell a dead label from a busy one: both have a job waiting past
    BLACKSMITH_STALL_MINUTES. A snapshot without `label_started` (an older janitor), a truncated one (its listing
    missed in-flight runs, so it can miss a running job or a start: any `truncated` but false, as
    pr_runner_pool.snapshot_truncated() reads it), an undated one or one older than BLACKSMITH_DEAD_EVIDENCE_MINUTES
    by `now` (a datetime; the wall clock when None) proves nothing. A complete listing still carries `unread_runs`
    (runs whose jobs could not be read, nearly every sweep), which may hide a start too; that is accepted, since a
    wrong call only sends the job to a label that showed life. An idle healthy label looks dead too: callers
    prefer a label that shows life and fall back to their own order when none does, so the only cost is not
    choosing a label with no evidence for it."""
    import datetime as dt

    if not isinstance(snapshot, Mapping):
        return False
    pools, starts = snapshot.get("pools"), snapshot.get("label_started")
    if not isinstance(pools, Mapping) or not isinstance(starts, Mapping):
        return False
    if "truncated" in snapshot and snapshot.get("truncated") is not False:
        return False

    def moment(value: Any) -> dt.datetime | None:
        try:
            parsed = dt.datetime.fromisoformat(str(value or "").replace("Z", "+00:00"))
        except ValueError:
            return None
        return parsed if parsed.tzinfo is not None else None

    generated = moment(snapshot.get("generated_at"))
    if generated is None:
        return False
    now = now if isinstance(now, dt.datetime) and now.tzinfo is not None else dt.datetime.now(dt.timezone.utc)
    if (now - generated).total_seconds() / 60 > BLACKSMITH_DEAD_EVIDENCE_MINUTES:
        return False
    entry = pools.get(label)
    try:
        running = int(entry.get("running", 0)) if isinstance(entry, Mapping) else 0
    except (TypeError, ValueError):
        return False
    if running > 0:
        return False
    started = moment(starts.get(label))
    return started is None or (generated - started).total_seconds() / 60 >= BLACKSMITH_DEAD_MINUTES



def dead_macos_26(snapshot: Mapping[str, Any] | None, now: Any = None) -> set[str]:
    """The Blacksmith macOS 26 labels (BLACKSMITH's first two) the snapshot shows dead (blacksmith_dead()). A dead
    label counts as stalled (Pool.stalled): the stall rule alone reads a dead label whose queue was cleared as free
    slots.

    While one label shows life, the other's showing nothing is enough. With both showing nothing, an idle healthy
    label looks dead too (blacksmith_dead()), so only a label holding a job left waiting (stuck_queue()) is dead:
    in a quiet hour both labels stay usable, and with both labels stuck every job stays on the owned route. Until
    2026-11-17 both dead read as none dead, and a dead label's free-looking slots took jobs and the retry label."""
    labels = set(BLACKSMITH[:2])
    out = {label for label in labels if blacksmith_dead(snapshot, label, now)}
    return out if out < labels else {label for label in out if stuck_queue(snapshot, label)}


def stuck_queue(snapshot: Mapping[str, Any] | None, label: str) -> bool:
    """Whether the snapshot shows `label` holding a queued job that waited BLACKSMITH_STALL_MINUTES when the
    snapshot was made (its own figure, not aged by now: the wait it saw went unserved then). A job queued a minute
    before the snapshot says nothing yet; a moving label starts one in a few minutes."""
    pools = snapshot.get("pools") if isinstance(snapshot, Mapping) else None
    entry = pools.get(label) if isinstance(pools, Mapping) else None
    if not isinstance(entry, Mapping):
        return False
    try:
        return int(entry.get("queued", 0)) > 0 and float(entry.get("oldest_queued_minutes", 0)) >= BLACKSMITH_STALL_MINUTES
    except (TypeError, ValueError):
        return False


# One job queued on the 12vcpu label already means it has no idle host: it is served by one Blacksmith macOS host
# (single-host-fallbacks.json), the capacity of 5 above is a count the picker assumes, not one the vendor grants.
# 2026-11-29: compile admission 141274494514 (run 46239994547) waited 19.6 min there while a 6vcpu job of the same
# run started in 49 s, and the 10 jobs fanned out behind it waited up to 18 min. The picker counted a free slot
# (capacity - running, queued ignored) and gave it the whole run or the borrowed compile.
LARGE_BACKED_UP_QUEUED = 1


def large_backed_up(label: str, queued: int) -> bool:
    """Whether `label` is the 12vcpu one and has a queued job: no room for a new run, a last resort only (the pool is
    routed around, never switched off: an all-backed-up snapshot still picks it, as for any stalled label)."""
    return label == BLACKSMITH[0] and queued >= LARGE_BACKED_UP_QUEUED


def blacksmith_stalled(queued: int, oldest_queued_minutes: float, age: float = 0.0) -> bool:
    """The one stall rule for a Blacksmith label: its oldest queued job has waited
    BLACKSMITH_STALL_MINUTES by now (the snapshot's figure plus the snapshot's age).

    The janitor snapshot carries no start times; on a first-in, first-out label queue a job that
    started since would have been that oldest one, so the wait alone says nothing has started."""
    return queued > 0 and oldest_queued_minutes + max(0.0, age) >= BLACKSMITH_STALL_MINUTES


def planned_jobs(env: Mapping[str, str]) -> int:
    """Estimate a run's peak macOS job count from its workflow inputs."""
    if (env.get("RUN_JOBS") or "").isdigit():
        return max(0, int(env["RUN_JOBS"]))
    if not any((env.get(key) or "") == "true" for key in ("RUN_MACOS", "RUN_CLI", "RUN_CLAUDE_WRAPPER", "RUN_REMOTE_DAEMON", "RUN_SWIFT_PACKAGES", "RUN_RELEASE_BUILD")):
        return 0
    jobs = 1
    if env.get("RUN_FULL_SUITE") == "true":
        jobs += 7
    elif env.get("RUN_UNIT_SUITE") == "true" and env.get("RUN_UNIT_IN_ADMISSION") != "true":
        jobs += 1
    jobs += sum(env.get(key) == "true" for key in ("RUN_CLAUDE_WRAPPER", "RUN_REMOTE_DAEMON", "RUN_SWIFT_PACKAGES", "RUN_RELEASE_BUILD", "RUN_CLI"))
    return jobs


def write_outputs(choice: Choice, jobs: int, path: str | None = None,
                  env: Mapping[str, str] | None = None) -> dict[str, str]:
    """Write the stable output names consumed by ci.yml and ci-macos.yml."""
    env = {} if env is None else env
    values = {key: "" for key in ("runner", "xcode_app", "retry_runner", "shard_runner", "owned_jobs", "root_runner", "side_runner", "light_side_runner", "light_side_jobs", "gui_runner", "admission_runner", "admission_route", "admission_warm")}
    configured = set()
    try:
        raw_slots = json.loads(env.get("CI_OWNED_POOL_SLOTS", "{}"))
        if isinstance(raw_slots, dict):
            configured = {str(label) for label in raw_slots}
    except (TypeError, ValueError):
        pass
    def role_label(role: str) -> str:
        """Return the configured role label for the selected owned pool."""
        if not choice.owned:
            return ""
        match = OWNED_FAMILY.fullmatch(choice.label)
        if not match:
            return ""
        namespace = f"{match.group('namespace')}-" if match.group("namespace") else ""
        return f"glaeda-{namespace}{role}-{match.group('class')}-xcode-{match.group('version')}"

    root = role_label("root")
    side = role_label("side")
    gui = role_label("gui")
    if root not in configured:
        root = ""
    if side not in configured:
        side = ""
    if gui not in configured:
        gui = ""
    owned_jobs: list[str] = []
    if choice.owned:
        if env.get("RUN_MACOS") == "true":
            owned_jobs.append("admission")
        if env.get("RUN_FULL_SUITE") == "true":
            owned_jobs.extend(f"shard-{index}" for index in range(1, 9))
            owned_jobs.append("lag")
        if env.get("RUN_CLI") == "true":
            owned_jobs.append("cli-product")
        # swift-package-tests first builds the Release Ghostty CLI helper
        # against an SDK 15 Xcode when this run is a full suite that also
        # checks the Release build. Only the Blacksmith macOS 15 image carries
        # that SDK; the minis have Xcode 26.6 alone, where ci-macos.yml's
        # "Select helper Xcode" exits non-zero rather than falling back. So the
        # lane takes an owned Mac only when it builds no helper
        # (pr_runner_pool.package_lane_owned()).
        helper_build = env.get("RUN_FULL_SUITE") == "true" and env.get("RUN_RELEASE_BUILD") == "true"
        for key, lane in (("RUN_CLAUDE_WRAPPER", "claude-wrapper"),
                          ("RUN_REMOTE_DAEMON", "remote-daemon"),
                          ("RUN_SWIFT_PACKAGES", "swift-package"),
                          ("RUN_RELEASE_BUILD", "release-build")):
            if lane == "swift-package" and helper_build:
                continue
            if env.get(key) == "true":
                owned_jobs.append(lane)
    values.update(runner=choice.label, xcode_app=choice.xcode_app,
                  retry_runner=choice.retry_label if choice.owned and choice.retry_label else choice.label,
                  shard_runner=choice.label,
                  persistent="true" if choice.owned else "false", jobs=str(jobs),
                  placed=str(jobs if choice.owned else 0),
                  owned_jobs=f" {' '.join(owned_jobs)} " if owned_jobs else "",
                  root_runner=root, side_runner=side or choice.label, gui_runner=gui,
                  admission_runner=json.dumps([root]) if root and "admission" in owned_jobs
                  else json.dumps([choice.admission_label])
                  if choice.admission_label and not choice.owned and env.get("RUN_MACOS") == "true" else "")
    if path:
        with open(path, "a", encoding="utf-8") as handle:
            for key, value in values.items():
                handle.write(f"{key}={value}\n")
    return values


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser()
    parser.add_argument("--jobs", type=int, default=None)
    args = parser.parse_args(argv)
    jobs = max(0, args.jobs if args.jobs is not None else planned_jobs(env))
    repository = env.get("GH_REPO") or env.get("GITHUB_REPOSITORY") or ""
    head = env.get("HEAD_REPO") or repository
    trusted_fork = (env.get("CI_PR_POOL_FORK_ALLOWED") or "").strip() == "1"
    # Only the routing App's token can list the org's runners; GH_TOKEN (the
    # job's GITHUB_TOKEN) still reads the janitor snapshot.
    choice = pick(observe(token=env.get("ROUTE_TOKEN") or env.get("GH_TOKEN") or "", repository=repository,
                       jobs=jobs, env=env, fork=head != repository and not trusted_fork,
                       read_runners=bool(env.get("ROUTE_TOKEN"))))
    values = write_outputs(choice, jobs, env.get("GITHUB_OUTPUT"), env)
    for key, value in values.items():
        print(f"{key}={value}")
    print(f"Selected {choice.label}: {choice.reason}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
