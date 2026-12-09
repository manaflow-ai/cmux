#!/usr/bin/env python3
"""Pick the macOS pool an E2E run lands on.

test-e2e.yml and scripts/ci/dispatch-focused-test.py both call this, so a
workflow started from the Actions UI, `gh workflow run`, or run-e2e.sh applies
one rule.

`runner: auto` means `vars.MACOS_RUNNER_TESTS` when it names a pool, else the
6vcpu macOS 26 pool. On that default an E2E run takes a pool by the rule pull
request CI uses (pr_runner_pool.py, whose decide() this calls), limited to the
macOS 26 pools:

    order     vars.CI_PR_POOL_ORDER without its macOS 15 pool; by default
                blacksmith-6vcpu-macos-26 (12vcpu left the default 2026-11-28: it started
                nothing for 50 min, run 46162674498)
    headroom  a machine free on that label's Blacksmith plan capacity, or at most
              vars.CI_PR_POOL_MAX_QUEUED jobs queued (default 0), and no
              queued release or nightly job on the pool

The only Blacksmith pool E2E takes is 6vcpu (E2E_POOLS): 12vcpu left the
auto pick on 2026-11-28, when it started nothing for 50 min ("Stop relying on
Blacksmith; use Freestyle capacity"), and stays an explicit choice only. A
release or nightly job queued on 6vcpu keeps E2E on the default. E2E never goes to macOS 15, whose Xcode and app-host tests differ from
the macOS 26 lane E2E answers for.

The queue comes from the queue janitor's `macos-pool-load` snapshot, the one
pull request CI reads (only a copy uploaded by a run on main counts). Runs
created since the snapshot are replayed before choosing, one job each:
in-flight E2E runs on the pool their title names ("<filter> on <runner> @
<ref>"), and in-flight pull request CI runs through the pull request rule
over its whole order (or on their lane, when the snapshot's copied settings
show pull request routing off). The replay treats macOS 15 as usable without
checking its Xcode pin, so it can lean slightly toward macOS 26 headroom. A 6vcpu `auto` run started from the Actions UI is
titled with the default (run-name cannot read job outputs), so it counts
there wherever it landed; run-e2e.sh names its pool, so its titles are exact.

API budget: at most four requests per decision, never retried or polled (the
artifact listing, its download, and one page each of E2E and pull request CI
runs since the snapshot), plus one for the pull request runs of the live
window when the runners are read live (below). The GITHUB_TOKEN allows about 1000 requests an hour
for the whole repository, so listing jobs here is out of reach.

Anything uncertain stays on the 6vcpu default: an API error, a missing, stale
or malformed snapshot, an order with no macOS 26 pool, or an invalid setting.
`vars.CI_E2E_LARGE_POOL_OVERFLOW == '0'` turns the choice off without reading
the queue. An explicit runner, or a variable naming any other pool, is never
rerouted.

Owned Macs (glaeda-<class>-xcode-<version>, pr_runner_pool.persistent) join
the choice exactly as they do for pull requests: only when
`vars.CI_PR_POOL_OWNED == '1'`, only the labels for the lane's Xcode pin
(vars.CMUX_CI_XCODE_APP_PR), ahead of Blacksmith, on a snapshot younger than
pr_runner_pool.MAX_SNAPSHOT_MINUTES, and by pull request CI's queue rule
(vars.CI_PR_POOL_QUEUE_ROUNDS, `--queue-rounds`): an owned pool takes the run
while its job starts there within that many job lengths, whatever
Blacksmith's wait, and the queue stays within machines x (1 + rounds)
(pr_runner_pool.owned_room()). Without the rounds the picker used the kill
switch rule, which counts every in-flight run's whole future peak (the
janitor's `committed`) as taken now: on 2026-09-25 that read 43 of 32 std
machines taken while 8 ran (run 36136190497, an iOS run on this rule).
`--queue-rounds 0` restores it; a caller that omits the flag gets it too.
The rounds decide only whether an owned pool takes the run: when none does,
the Blacksmith pool is chosen by the headroom rule above, as before.
ci-owned-pool-rescue.yml gives a test-e2e.yml run's owned jobs the same
queue allowance as a CI run's before it moves them. An E2E run holds one machine at a time
(build, then test), so it needs one free machine. glaeda gives both jobs the
mini's canonical-root token, so when CI_OWNED_POOL_SLOTS gives the pool a root
count (pr_runner_pool.root_label()) the run takes the root label and needs a
free root runner as well. An owned pool is never the
fewest-queued fallback: with no room within the rounds the run takes Blacksmith. A job
that waits on, or is refused by, an owned Mac is re-run by
ci-owned-pool-rescue.yml. A re-run that keeps attempt 1's pick, and every
attempt from 3 on, takes retry_runner(); a full re-run's attempt 2 takes its
own new pick (test-e2e.yml's `picked_attempt`). That holds for an explicit
owned runner too.

Live owned capacity: with the org App's token (ROUTE_TOKEN; test-e2e.yml mints
it for this repository's runs while owned pools are on), the owned pools are
counted from the runners API as pull request CI counts them
(pr_runner_pool.live_owned_free, live_online and live_pools): idle runners
carrying the label are its free machines, and the online ones its capacity.
An App without the organization runners permission gets a repository-only
token (test-e2e.yml's second mint), as pull request CI does. Only the pull request runs of the last
pr_runner_pool.LIVE_WINDOW_MINUTES are charged to the owned pools, since an
older run's jobs are already on runners and show busy there; the rest of the
snapshot window counts on the Blacksmith pools only. Every in-flight E2E run
naming an owned pool is still charged there: one can wait in its `sibling`
job for a same-commit compile for up to 30 minutes holding no Mac yet, so the
runners API cannot see it. That errs high by the few E2E runs already
running. Without the token, or on any error listing runners, the snapshot decides as before. The listing uses
the App's own request budget, not the GITHUB_TOKEN's.
An `auto` run started from the Actions UI is titled with the 6vcpu default,
so the replay counts it there even when it took an owned Mac; run-e2e.sh
names the pool it chose, so its runs are counted where they are.

Only cmuxTests runs go to an owned Mac on `auto` for now: UI tests need
Automation Mode enabled without authentication, which takes an admin on
each Mac (`sudo automationmodetool enable-automationmode-without-authentication`)
and the job's runner user cannot do it. Once the fleet has it,
`vars.CI_E2E_OWNED_UI == '1'` lets UI runs take owned Macs too.

Blacksmith's macOS sessions sit at a locked screen, so no app comes to the
front and every UI test fails after a minute ("Failed to activate
application"; runs 36311300649, 36314786865 and 36315094804 on 2026-09-27,
while the same tests passed on owned Macs). So an unpinned UI run that may
take an owned Mac never ends on Blacksmith while an owned pool has machines
(ui_owned_runner(), applied last wherever a UI run's pool is chosen: here
and in dispatch-focused-test.py): with no owned room it queues on the owned
pool, whatever the rule above or its fallbacks picked, and a re-run of it
stays there too (retry_runner()). That overrides "an owned pool is never
the fewest-queued fallback" and the move to Blacksmith for re-runs, for UI
runs only. It overrides "an explicit runner is never rerouted" too, for the
Blacksmith macOS 26 and macos-latest pools only (BLACKSMITH_NO_UI): their
sessions cannot capture the screen either, so a recorded UI run pinned there
fails in its capture preflight before any test runs (every one of 21 such runs
between 2026-09-27 and 2026-09-28, 2 of them on macos-latest, e.g. run
36426283823). A pinned macOS 15 run, an owned label, or a fleet the rule above
leaves alone keeps its pin. A moved run keeps its pinned title, so the replay
charges it to the Blacksmith pool it names, as for a moved `auto` run.
"""
from __future__ import annotations

import argparse
import dataclasses
import json
import datetime as dt
import os
from collections.abc import Callable, Mapping, Sequence
from pathlib import Path
import re
import sys
from typing import Any, Protocol

sys.path.insert(0, str(Path(__file__).resolve().parent))
import pr_runner_pool  # noqa: E402
import simple_pool_picker  # noqa: E402
import need_pools  # noqa: E402  (a cmux-need-* runner choice -> its carrier label)

SMALL_RUNNER = pr_runner_pool.DEFAULT_RUNNER
LARGE_RUNNER = pr_runner_pool.LARGE_RUNNER
# The Blacksmith pools E2E may take, all macOS 26. Owned pools for the lane's
# Xcode pin join them when CI_PR_POOL_OWNED is 1 (e2e_pool()).
E2E_POOLS = (SMALL_RUNNER,)
# Blacksmith pools that cannot run UI tests (see the module docstring), so a UI
# run pinned to one still moves to an owned pool with machines.
BLACKSMITH_NO_UI = (LARGE_RUNNER, *E2E_POOLS, "blacksmith-6vcpu-macos-latest")
E2E_WORKFLOW = "test-e2e.yml"
# Most machines one E2E run holds at once: the build job, then the test job.
E2E_JOBS = 1

# Repository variables. The kill switch turns the choice off when set to "0";
# the order and threshold are pull request CI's own.
OVERFLOW_VARIABLE = "CI_E2E_LARGE_POOL_OVERFLOW"
ORDER_VARIABLE = pr_runner_pool.ORDER_VARIABLE
MAX_QUEUED_VARIABLE = pr_runner_pool.MAX_QUEUED_VARIABLE
QUEUE_ROUNDS_VARIABLE = pr_runner_pool.QUEUE_ROUNDS_VARIABLE
OWNED_VARIABLE = pr_runner_pool.OWNED_VARIABLE
SLOTS_VARIABLE = pr_runner_pool.SLOTS_VARIABLE
PR_XCODE_VARIABLE = pr_runner_pool.PR_XCODE_VARIABLE
OWNED_UI_VARIABLE = "CI_E2E_OWNED_UI"

# The whole API budget of one decision; see the module docstring.
MAX_API_CALLS = 4
TITLE_RUNNER = re.compile(r" on (?P<runner>\S+) @ ")


@dataclasses.dataclass(frozen=True)
class PoolLoad:
    snapshot: Mapping[str, Any]
    # In-flight E2E runs created since the snapshot, by the pool each names.
    e2e_since: Mapping[str, int] = dataclasses.field(default_factory=dict)
    # In-flight pull request CI runs created since the snapshot.
    pull_requests_since: int = 0
    # Idle runners per owned label, read live (None: the snapshot decides),
    # the online ones (its capacity; None: the slot counts), and the pull
    # request runs of the live window, the only ones charged to an owned pool then.
    live_owned: Mapping[str, int] | None = None
    live_online: Mapping[str, int] | None = None
    pull_requests_recent: int = 0


class ApiClient(Protocol):
    """pr_runner_pool.GitHub, or anything with the same shape."""

    def snapshot(self, *, now: dt.datetime) -> Mapping[str, Any] | None: ...

    def runs_since(self, workflow: str, since: str, **filters: str) -> list[Mapping[str, Any]]: ...

    def pull_request_runs_since(self, since: str, *, exclude_run_id: int | None) -> int: ...


def enabled(value: str | None) -> bool:
    """Whether the choice is on. Unset or anything but "0" is on."""
    return (value or "").strip() != "0"


def settings(order: str | None, max_queued: str | None, owned: str | None = None,
             pr_xcode_app: str | None = None, queue_rounds: str | None = None) -> pr_runner_pool.Settings | None:
    """Pull request CI's order and threshold; None when either is invalid.

    Owned pools stay in the order only when `owned` is "1", and only for the
    lane's Xcode pin, exactly as for pull requests. `queue_rounds` is
    CI_PR_POOL_QUEUE_ROUNDS ("" when unset, the default); None, from a caller
    that never reads it, means no rounds (pr_runner_pool.settings()).
    """
    return pr_runner_pool.settings(None, order, max_queued, owned, pr_xcode_app, queue_rounds)


def e2e_pool(label: str) -> bool:
    """A pool an E2E run may take: a macOS 26 Blacksmith pool or an owned one."""
    return label in E2E_POOLS or pr_runner_pool.persistent(label)


def owned_target(test_filter: str | None, owned_ui: str | None) -> bool:
    """Whether a run of this filter may take an owned Mac (see the module docstring).

    A filter is a UI run unless every entry names cmuxTests/, as test-e2e.yml's
    filter job reads it. No filter (an older caller) is allowed.
    """
    if test_filter is None or (owned_ui or "").strip() == "1":
        return True
    entries = [entry.strip() for entry in test_filter.split(",")]
    return bool(entries) and all(entry.startswith("cmuxTests/") for entry in entries)


def ui_run(test_filter: str | None) -> bool:
    """Whether a filter names any UI test: anything but cmuxTests/ entries."""
    if not test_filter:
        return False
    return not all(entry.strip().startswith("cmuxTests/") for entry in test_filter.split(","))


def retry_runner(label: str, *, ui: bool = False) -> str:
    """The pool a re-run attempt takes: never an owned one, which may be why it
    is re-run, except for a UI run, which cannot run on Blacksmith (see the
    module docstring) and waits for another owned Mac instead."""
    if ui and pr_runner_pool.persistent(label):
        return label
    return SMALL_RUNNER if pr_runner_pool.persistent(label) else label


def ui_owned_runner(label: str | None, *, test_filter: str | None, owned: str | None, owned_ui: str | None,
                    order: str | None, owned_slots: str | None, pr_xcode_app: str | None,
                    log: Callable[[str], None] = lambda message: None) -> str | None:
    """A UI run's pool, moved off Blacksmith onto an owned pool with machines (see the module docstring).

    Any other run, or an owned label, comes back unchanged, as does every
    label when no owned pool of the lane's Xcode pin has machines in
    `owned_slots` (the online runners when main() read them, else
    CI_OWNED_POOL_SLOTS): a drained fleet, its runners offline, keeps UI runs off it.
    """
    if (not ui_run(test_filter) or not label or pr_runner_pool.persistent(label)
            or (owned or "").strip() != "1" or not owned_target(test_filter, owned_ui)):
        return label
    slots = pr_runner_pool.slots(owned_slots, pr_xcode_app)
    limits = settings(order, "", owned, pr_xcode_app)
    pools = [p for p in (limits.order if limits else pr_runner_pool.owned_pools(pr_xcode_app))
             if pr_runner_pool.persistent(p) and slots.get(p, 0) > 0]
    if not pools:
        # A Blacksmith console is locked. Keep the tour queued on the
        # configured GUI label until a mini becomes available.
        configured = [p for p in (limits.order if limits else pr_runner_pool.owned_pools(pr_xcode_app))
                      if pr_runner_pool.persistent(p)]
        fallback = next((pr_runner_pool.gui_label(p) for p in configured
                         if pr_runner_pool.gui_label(p)), "")
        if fallback:
            log(f"{label} cannot run UI tests (a locked screen); waiting on {fallback}")
            return fallback
        return label
    # UI tours require the console-capable label. Keep the GUI label even when
    # its live count is zero so the tour queues for an unlocked mini instead
    # of falling back to a root or Blacksmith console.
    gui = pr_runner_pool.gui_label(pools[0])
    root = pr_runner_pool.root_label(pools[0])
    runner = (gui if gui
              else root if root and slots.get(root, 0) > 0
              else pools[0])
    log(f"{label} cannot run UI tests (a locked screen); queued on {runner} instead")
    return runner


def title_runner(run: Mapping[str, Any]) -> str | None:
    """The pool an E2E run's title names, or None."""
    match = TITLE_RUNNER.search(str(run.get("display_title") or ""))
    return match.group("runner") if match else None


def e2e_by_pool(runs: Sequence[Mapping[str, Any]], *, exclude_run_id: int | None) -> dict[str, int]:
    counts: dict[str, int] = {}
    for run in runs:
        if run.get("id") == exclude_run_id or run.get("status") == "completed":
            continue
        runner = title_runner(run)
        if runner:
            counts[runner] = counts.get(runner, 0) + 1
    return counts


def measure_load(client: ApiClient, *, now: dt.datetime, exclude_run_id: int | None = None,
                 live_owned: Mapping[str, int] | None = None,
                 live_online: Mapping[str, int] | None = None) -> PoolLoad | None:
    """The janitor snapshot and the runs since it, or None when there is no usable snapshot.

    With `live_owned` (idle runners per owned label; `live_online`, the online
    ones), the runs of the live window are counted too. Raises (from the client) on an API failure.
    """
    snapshot = client.snapshot(now=now)
    if not isinstance(snapshot, Mapping) or not snapshot.get("generated_at"):
        return None
    if pr_runner_pool.snapshot_truncated(snapshot):
        return None  # a partial queue is no usable snapshot (the default keeps its say)
    since = str(snapshot["generated_at"])
    load = PoolLoad(
        snapshot,
        e2e_by_pool(client.runs_since(E2E_WORKFLOW, since), exclude_run_id=exclude_run_id),
        client.pull_request_runs_since(since, exclude_run_id=exclude_run_id),
    )
    if live_owned is None:
        return load
    window = pr_runner_pool.iso(now - dt.timedelta(minutes=pr_runner_pool.LIVE_WINDOW_MINUTES))
    return dataclasses.replace(
        load, live_owned=live_owned, live_online=live_online,
        pull_requests_recent=client.pull_request_runs_since(window, exclude_run_id=exclude_run_id),
    )


def decide(load: PoolLoad | None, limits: pr_runner_pool.Settings, *, now: dt.datetime,
           owned_slots: Mapping[str, int] | None = None, jobs: int = E2E_JOBS,
           owned_choices: Sequence[str] | None = None) -> pr_runner_pool.Choice:
    """The pull request rule over the macOS 26 and owned pools. An empty runner keeps the default.

    `jobs` is the most machines one run holds at once (E2E_JOBS for an E2E
    run); ios_runner_pool.py passes its own lane's peak. `owned_choices`
    limits which owned pools the run itself may take (None: any), while
    the replay of newer runs still spreads over the whole order.
    """
    if load is None:
        return pr_runner_pool.Choice("", "", "no readable pool snapshot")
    pools = [label for label in limits.order if e2e_pool(label)]
    if not pools:
        return pr_runner_pool.Choice("", "", f"{ORDER_VARIABLE} names no macOS 26 pool")
    snapshot, capacity = live_view(load, owned_slots)
    live = load.live_owned is not None
    placed: dict[str, int] = {}
    owned_since: dict[str, int] = {}
    for label, count in load.e2e_since.items():
        # A run on an owned pool's root runners holds one of its machines. On an
        # owned pool it is charged the E2E_JOBS it holds, as a pull request run is
        # charged its marker's peak; `placed` would charge a replayed PR run's.
        pool = pr_runner_pool.pool_label(label)
        target = owned_since if pr_runner_pool.persistent(pool) else placed
        target[pool] = target.get(pool, 0) + count * (E2E_JOBS if target is owned_since else 1)
    routed, ephemeral = load.pull_requests_since, 0
    if live:
        # Only the window's pull request runs may still take an owned machine;
        # the older ones count on the Blacksmith pools only.
        routed = min(routed, load.pull_requests_recent)
        ephemeral = load.pull_requests_since - routed
    lane = pr_routing_off(load.snapshot)
    if lane is not None:
        # Pull request runs are not being routed, so each stays on its lane.
        placed[lane] = placed.get(lane, 0) + routed + ephemeral
        routed = ephemeral = 0
    def rule(settings: pr_runner_pool.Settings, choose_from: list[str]) -> pr_runner_pool.Choice:
        return pr_runner_pool.decide(
            snapshot, settings, now=now, xcode_pins={},
            routed_since=routed, ephemeral_since=ephemeral, auto_xcode=True,
            placed=placed, owned_since=owned_since, choose_from=choose_from,
            owned_slots=capacity, jobs=jobs, root_jobs=jobs,
        )

    chosen_from = [label for label in pools if owned_choices is None or
                   not pr_runner_pool.persistent(label) or label in owned_choices]
    choice = rule(limits, chosen_from)
    blacksmith = [label for label in pools if not pr_runner_pool.persistent(label)]
    if limits.queue_rounds and blacksmith and choice.runner and not pr_runner_pool.persistent(choice.runner):
        # The rounds decide only whether an owned pool takes the run; the
        # Blacksmith pool is the headroom rule's, as without them (the first
        # pool with a free machine, then the shorter queue in rounds).
        choice = rule(dataclasses.replace(limits, queue_rounds=0), blacksmith)
        # Name the owned pools this run could take: one owned_choices left
        # out (the iOS lane's light pool) was not full, only not allowed.
        allowed = [label for label in chosen_from if pr_runner_pool.persistent(label)]
        if allowed:
            which = "no owned pool" if owned_choices is None else f"no room on {', '.join(allowed)}"
            choice = dataclasses.replace(choice, reason=f"{which} within {limits.queue_rounds} queue "
                                                        f"round(s); {choice.reason}")
    if live and pr_runner_pool.persistent(choice.runner):
        choice = dataclasses.replace(choice, reason=f"{choice.reason}; owned machines read live from the runners API")
    return choice


def live_view(load: PoolLoad, owned_slots: Mapping[str, int] | None) -> tuple[Mapping[str, Any], dict[str, int]]:
    """The snapshot and owned capacities decide() reads: the owned counts read live when the runners were.

    Idle runners replace the snapshot's owned counts, and online ones the
    slot counts, as pull request CI reads them (pr_runner_pool.choose). No
    older runs are passed (`older={}`): a fully busy owned label is not
    charged the queued jobs of pull request runs from before the live
    window, so it may look shorter than it is; ci-owned-pool-rescue.yml
    moves a job that then waits too long.
    """
    capacity = dict(owned_slots or {})
    if load.live_owned is None:
        return load.snapshot, capacity
    return pr_runner_pool.live_pools(load.snapshot, load.live_owned or {}, capacity, {}, load.live_online)


def pr_routing_off(snapshot: Mapping[str, Any]) -> str | None:
    """The lane pull request runs stay on when the janitor saw their routing off, else None.

    The janitor copies MACOS_RUNNER_PR and the CI_PR_POOL_* variables into the
    snapshot. Routing is off when the kill switch is 0 or the lane is not the
    6vcpu macOS 26 pool; the runs then use the lane (or its 6vcpu fallback).
    """
    copied = snapshot.get("settings")
    if not isinstance(copied, Mapping):
        return None
    lane = str(copied.get("lane") or "").strip()
    if (str(copied.get("overflow") or "").strip() == "0") or (lane and lane != SMALL_RUNNER):
        return lane or SMALL_RUNNER
    return None


def auto_runner(
    default: str | None,
    *,
    enabled: bool,
    limits: pr_runner_pool.Settings | None,
    measure: Callable[[], PoolLoad | None],
    now: dt.datetime,
    log: Callable[[str], None] = lambda message: None,
    owned_slots: Mapping[str, int] | None = None,
) -> str | None:
    """The pool an unpinned run lands on, given what `auto` means.

    Only the 6vcpu macOS 26 default is routed. None stays None: a caller that
    could not establish the default must not act on a guess. `measure` is
    called only when routing is possible, and any error it raises keeps the
    default.
    """
    if default != SMALL_RUNNER:
        return default
    if not enabled:
        log(f"{OVERFLOW_VARIABLE}=0; staying on {SMALL_RUNNER}")
        return default
    if limits is None:
        log(f"invalid {ORDER_VARIABLE}, {MAX_QUEUED_VARIABLE} or {QUEUE_ROUNDS_VARIABLE}; staying on {SMALL_RUNNER}")
        return default
    if not any(e2e_pool(label) for label in limits.order):
        log(f"{ORDER_VARIABLE} names no macOS 26 pool; staying on {SMALL_RUNNER}")
        return default
    try:
        load = measure()
        choice = decide(load, limits, now=now, owned_slots=owned_slots)
        if not choice.runner:
            log(f"{choice.reason}; staying on {SMALL_RUNNER}")
            return default
        shown = [label for label in limits.order if pr_runner_pool.persistent(label)] + list(E2E_POOLS)
        # The counts decide() read: live for the owned labels when the runners were read.
        seen, capacity = live_view(load, owned_slots)
        queue = "; ".join(pr_runner_pool.describe(seen, label, capacity) for label in shown)
    except Exception as error:  # noqa: BLE001 - every failure is fail-safe
        log(f"could not read the runner queue ({error}); staying on {SMALL_RUNNER}")
        return default
    # glaeda gives an E2E job, which it does not know, the mini's root token,
    # so a pool with a root count sends it to its root runners.
    runner = choice.root_runner or choice.runner
    log(f"{choice.reason} -> {runner} (janitor saw {queue})")
    return runner


def resolve(
    requested: str | None,
    variable: str | None,
    *,
    overflow: str | None,
    order: str | None,
    max_queued: str | None,
    measure: Callable[[], PoolLoad | None],
    now: dt.datetime,
    log: Callable[[str], None] = lambda message: None,
    owned: str | None = None,
    owned_slots: str | None = None,
    pr_xcode_app: str | None = None,
    test_filter: str | None = None,
    owned_ui: str | None = None,
    queue_rounds: str | None = None,
) -> str:
    """The runner label for a workflow run, from its inputs and variables."""
    requested = (requested or "").strip()
    # A cmux-need-* choice (the workflow's runner input) is the carrier label its pool maps to (need_pools).
    if requested.startswith("cmux-need-"):
        requested = need_pools.resolves_to(requested) or requested
    if requested and requested != "auto":
        if requested not in BLACKSMITH_NO_UI:
            # An owned pool asked for by name still takes its root runners, as auto_runner() does: glaeda gives
            # the build a canonical root, and only the root runners' gate keeps a root free for what they take.
            # On the pool label a non-root runner took the build, and E2E builds on two of them held both of a
            # mini's roots while its root runner's compile admission waited (2026-09-28, cmux10s).
            root = pr_runner_pool.root_label(requested)
            if root and pr_runner_pool.slots(owned_slots, pr_xcode_app).get(root, 0) > 0:
                log(f"{requested} -> {root} (an E2E build takes a canonical root)")
                return root
            return requested
        return ui_owned_runner(requested, test_filter=test_filter, owned=owned, owned_ui=owned_ui, order=order,
                               owned_slots=owned_slots, pr_xcode_app=pr_xcode_app, log=log) or requested
    if (owned or "").strip() == "1" and not owned_target(test_filter, owned_ui):
        log(f"a UI run and {OWNED_UI_VARIABLE} is not 1; no owned Mac")
        owned = ""
    default = (variable or "").strip() or SMALL_RUNNER
    label = auto_runner(
        default,
        enabled=enabled(overflow),
        limits=settings(order, max_queued, owned, pr_xcode_app, queue_rounds),
        measure=measure,
        now=now,
        log=log,
        owned_slots=pr_runner_pool.slots(owned_slots, pr_xcode_app),
    ) or SMALL_RUNNER
    return ui_owned_runner(label, test_filter=test_filter, owned=owned, owned_ui=owned_ui, order=order,
                           owned_slots=owned_slots, pr_xcode_app=pr_xcode_app, log=log) or label


def read_live_runners(repo: str, env: Mapping[str, str], owned: str | None,
                      pr_xcode_app: str | None) -> list[Mapping[str, Any]] | None:
    """The repository's runners from the runners API, or None.

    Needs the org App's token (ROUTE_TOKEN), owned pools on and a pin that
    names an owned pool; any error leaves the snapshot and CI_OWNED_POOL_SLOTS to decide.
    """
    token = (env.get("ROUTE_TOKEN") or "").strip()
    if not token or not repo or (owned or "").strip() != "1" or not pr_runner_pool.owned_pools(pr_xcode_app):
        return None
    try:
        return pr_runner_pool.GitHub(token, repo).runners()
    except Exception as error:  # noqa: BLE001 - the snapshot path still decides
        print(f"could not list runners ({error}); using the snapshot", file=sys.stderr)
        return None


def live_owned(runners: Sequence[Mapping[str, Any]] | None,
               pr_xcode_app: str | None) -> tuple[dict[str, int], dict[str, int]] | None:
    """Idle and online runners per owned label (and its root label), or None without a listing."""
    if runners is None:
        return None
    labels = pr_runner_pool.owned_pools(pr_xcode_app)
    labels += tuple(pr_runner_pool.root_label(label) for label in labels)
    return pr_runner_pool.live_owned_free(runners, labels), pr_runner_pool.live_online(runners, labels)


def read_live_owned(repo: str, env: Mapping[str, str], owned: str | None,
                    pr_xcode_app: str | None) -> tuple[dict[str, int], dict[str, int]] | None:
    """Idle and online runners per owned label (and its root label) from the runners API, or None."""
    return live_owned(read_live_runners(repo, env, owned, pr_xcode_app), pr_xcode_app)


# A RUNNER_POOLS `_dead` mark the latest write of the variable still holds: runner_pools.py rewrites the value
# (and its `_updated`) whenever a mark is added, refreshed, expired or cleared, so a mark as new as `_updated`
# has not been cleared by any pass since, however old it is. simple_pool_picker.marked_dead() drops it after
# DEAD_MARK_TTL_MINUTES all the same, which is right while the writer runs and wrong when it does not: on
# 2026-11-01 the marks of 01:31:51Z (the value's `_updated` too) lapsed at 02:01:51Z with no pass since, and the DEV
# publisher's --wait-owned pick at about 02:02Z put verify and tip-dmg-build on blacksmith-6vcpu-macos-26, which
# had 0 of 12 runners online (run 41261942674). Such a mark keeps counting for LINGERING_DEAD_MARK_MINUTES; the
# writer's next pass clears it at once if the label started a job, and a wrong call only waits on the owned fleet.
LINGERING_DEAD_MARK_MINUTES = simple_pool_picker.BLACKSMITH_DEAD_EVIDENCE_MINUTES
OWNED_ROLE = re.compile(r"^glaeda-(?:aws-)?(?:root|side|gui)-")


def _moment(value: Any) -> dt.datetime | None:
    try:
        parsed = dt.datetime.fromisoformat(str(value or "").replace("Z", "+00:00"))
    except ValueError:
        return None
    return parsed if parsed.tzinfo is not None else None


def lingering_dead(pools: Mapping[str, Any] | None, now: dt.datetime) -> set[str]:
    """The labels a RUNNER_POOLS `_dead` mark names that no later write of the variable cleared (the mark is at
    least as new as `_updated`), within LINGERING_DEAD_MARK_MINUTES of `now`. simple_pool_picker.marked_dead()'s
    fresh marks cover these while the writer runs; this keeps the ones it would let lapse while the writer does not."""
    pools = pools if isinstance(pools, Mapping) else {}
    marks = pools.get(simple_pool_picker.DEAD_MARKS_KEY)
    updated = _moment(pools.get("_updated"))
    if not isinstance(marks, Mapping) or updated is None:
        return set()
    out = set()
    for label, since in marks.items():
        seen = _moment(since)
        if seen is None or seen < updated or not (
                dt.timedelta(minutes=-5) <= now - seen < dt.timedelta(minutes=LINGERING_DEAD_MARK_MINUTES)):
            continue
        out.add(str(label))
    return out


def owned_from_slots(env: Mapping[str, str], classes: set[str]) -> tuple[simple_pool_picker.Pool, ...]:
    """The owned pools CI_OWNED_POOL_SLOTS configures for the lane's Xcode pin (and `classes`, when given), with
    their declared slots as capacity and no runner known idle: what a --wait-owned pick waits on when the runners
    read failed. Run 41261942674's read got HTTP 403 on both the glaeda-minis group and the org-wide list, so
    simple_pool_picker.observe() skipped every owned pool and the pick had nothing to wait on but a dead
    Blacksmith label, while the std minis sat idle."""
    xcode_app = env.get("CMUX_CI_XCODE_APP_PR", "")
    slots = simple_pool_picker._slots(env.get("CI_OWNED_POOL_SLOTS"))
    pools = []
    for label in sorted(slots, key=simple_pool_picker.owned_order):
        # A pool's own label only: its root-, side- and gui- labels are roles on the same machines.
        if not simple_pool_picker.OWNED_FAMILY.fullmatch(label) or OWNED_ROLE.match(label):
            continue
        if not simple_pool_picker.owned_matches_xcode(label, xcode_app):
            continue
        if classes and simple_pool_picker.owned_class(label) not in classes:
            continue
        if slots[label] <= 0:
            continue
        pools.append(simple_pool_picker.Pool(label, slots[label], free=0,
                                             xcode_app=simple_pool_picker.owned_xcode_app(label, xcode_app)))
    return tuple(pools)


def free_now(runners: Sequence[Mapping[str, Any]] | None, snapshot: Mapping[str, Any] | None, *,
             owned_slots: str | None, xcode_app: str | None, classes: set[str]) -> tuple[str, str]:
    """An owned label a one-job run starts on now, and why: (label, reason), the label "" when there is none.

    The candidates are the class pools CI_OWNED_POOL_SLOTS configures for the Xcode pin (and `classes`, when
    given), each followed by its root label. A label is free now when one of its runners is online and idle and
    the janitor snapshot shows no job queued on any label that runner carries, so no queued job takes it first.
    simple_pool_picker.state_from() counts every job queued on a pool's family against each runner of that
    family, which reads an idle runner that carries none of the queued labels as taken: on 2026-11-04 the DEV
    publisher's verify waited 67 min on glaeda-std-xcode-26.6 (0 runners online, 22 jobs queued; run
    41814294095) while three glaeda-root-std-xcode-26.6 runners on another Mac sat idle with nothing queued
    on their labels. Without a runners read or a readable snapshot nothing is free now."""
    if runners is None:
        return "", "no runners read"
    pools = (snapshot or {}).get("pools") if isinstance(snapshot, Mapping) else None
    if not isinstance(pools, Mapping):
        return "", "no readable pool snapshot"

    def queued(label: str) -> int:
        entry = pools.get(label)
        try:
            return max(0, int(entry.get("queued", 0))) if isinstance(entry, Mapping) else 0
        except (TypeError, ValueError):
            return 0

    candidates: list[str] = []
    for label in sorted(simple_pool_picker._slots(owned_slots), key=simple_pool_picker.owned_order):
        if not simple_pool_picker.owned_matches_xcode(label, xcode_app or ""):
            continue
        if classes and simple_pool_picker.owned_class(label) not in classes:
            continue
        candidates += [name for name in (label, pr_runner_pool.root_label(label)) if name and name not in candidates]
    for label in candidates:
        for runner in runners:
            names = [str(item.get("name", "")) for item in runner.get("labels", ()) if isinstance(item, Mapping)]
            if runner.get("status") != "online" or runner.get("busy") or label not in names:
                continue
            if not any(queued(name) for name in names):
                return label, f"{runner.get('name') or 'a runner'} is idle with no job queued on its labels"
    return "", f"no idle runner on {', '.join(candidates) or 'no configured owned label'} without a queue"


def main(argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None) -> int:
    env = os.environ if env is None else env
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--requested", default="", help="the workflow's runner input")
    parser.add_argument("--variable", default="", help="vars.MACOS_RUNNER_TESTS")
    parser.add_argument("--overflow", default="", help=f"vars.{OVERFLOW_VARIABLE}")
    parser.add_argument("--order", default="", help=f"vars.{ORDER_VARIABLE}")
    parser.add_argument("--max-queued", default="", help=f"vars.{MAX_QUEUED_VARIABLE}")
    parser.add_argument("--queue-rounds", default=None,
                        help=f"vars.{QUEUE_ROUNDS_VARIABLE} (\"\" is its default; omitted is 0)")
    parser.add_argument("--owned", default="", help=f"vars.{OWNED_VARIABLE}")
    parser.add_argument("--owned-slots", default="", help=f"vars.{SLOTS_VARIABLE}")
    parser.add_argument("--pr-xcode-app", default="", help=f"vars.{PR_XCODE_VARIABLE}")
    parser.add_argument("--test-filter", default=None, help="the workflow's test_filter input")
    parser.add_argument("--owned-ui", default="", help=f"vars.{OWNED_UI_VARIABLE}")
    parser.add_argument("--retry-of", help="print the pool a re-run of this label takes, and nothing else")
    parser.add_argument("--jobs", type=int, default=E2E_JOBS,
                        help="machines the run holds at once; an auto pick names an owned pool only with "
                             "that many free (cmux-next-dev-daily.yml asks 2 for verify and tip-dmg-build)")
    parser.add_argument("--wait-owned", action="store_true",
                        help="an auto pick with nothing free waits on the owned fleet (ci.yml's rule)")
    parser.add_argument("--blacksmith-labels", default="",
                        help="comma-separated Blacksmith labels the caller's jobs can run on; an auto pick "
                             "counts free room and returns a Blacksmith label only among these (default: all)")
    parser.add_argument("--owned-fallback", action="store_true",
                        help="print the first owned pool CI_OWNED_POOL_SLOTS configures for the Xcode pin and "
                             "--owned-classes (no API read), or nothing; cmux-next-dev-daily.yml's verify and "
                             "tip-dmg-build take it while every Blacksmith macOS 26 label is taking a breather")
    parser.add_argument("--owned-classes", default="",
                        help="comma-separated owned classes (std, light, xl) an auto pick may name or wait on "
                             "(default: all); cmux-next-dev-daily.yml keeps its download-bound jobs off light")
    parser.add_argument("--free-now", action="store_true",
                        help="print an owned label (a configured class pool for the Xcode pin and --owned-classes, "
                             "or its root label) with an idle runner no queued job waits for, or nothing; "
                             "cmux-next-dev-daily.yml's verify takes it before it waits on the fleet")
    args = parser.parse_args(argv)
    classes = {name.strip() for name in args.owned_classes.split(",") if name.strip()}
    unknown = sorted(classes - set(simple_pool_picker.RUN_CLASSES))
    if unknown:
        parser.error(f"--owned-classes: not an owned class: {', '.join(unknown)} "
                     f"(one of {', '.join(simple_pool_picker.RUN_CLASSES)})")

    if args.owned_fallback:
        fleet = () if (args.owned or "").strip() != "1" else owned_from_slots(
            {"CI_OWNED_POOL_SLOTS": args.owned_slots, "CMUX_CI_XCODE_APP_PR": args.pr_xcode_app}, classes)
        print(fleet[0].label if fleet else "")
        return 0

    if args.free_now:
        label, reason = "", "owned pools are off"
        if (args.owned or "").strip() == "1":
            repository = env.get("GH_REPO") or env.get("GITHUB_REPOSITORY") or ""
            runners = snapshot = None
            # The runners need the routing App (ROUTE_TOKEN); the janitor snapshot is a repository artifact
            # the job's own token reads.
            if (env.get("ROUTE_TOKEN") or "").strip() and repository:
                try:
                    runners = simple_pool_picker.LiveState(env["ROUTE_TOKEN"].strip(), repository).runners()
                except Exception as error:  # noqa: BLE001 - nothing is free now
                    print(f"could not list runners ({error})", file=sys.stderr)
            token = (env.get("GH_TOKEN") or env.get("ROUTE_TOKEN") or "").strip()
            if runners is not None and token:
                try:
                    snapshot = simple_pool_picker.LiveState(token, repository).snapshot()
                except Exception as error:  # noqa: BLE001 - nothing is free now
                    print(f"could not read the pool snapshot ({error})", file=sys.stderr)
            label, reason = free_now(runners, snapshot, owned_slots=args.owned_slots,
                                     xcode_app=args.pr_xcode_app, classes=classes)
        print(f"free now: {label or 'nothing'} ({reason})", file=sys.stderr)
        print(label)
        return 0

    # Auto choices use the shared live rule. Explicit labels retain the
    # workflow's direct-request contract and its validation below.
    # The shared simple picker has no test-filter or console-session
    # semantics. Let UI E2E runs reach resolve(), which applies the owned GUI
    # override before choosing a Blacksmith fallback.
    if (not args.retry_of and (args.requested or "auto").strip() == "auto"
            and not ui_run(args.test_filter)):
        values = dict(env)
        values.update({"CI_PR_POOL_OWNED": args.owned, "CI_OWNED_POOL_SLOTS": args.owned_slots,
                       "CI_PR_POOL_OVERFLOW": args.overflow, "MACOS_RUNNER_PR": args.variable,
                       "CMUX_CI_XCODE_APP_PR": args.pr_xcode_app})
        repository = values.get("GH_REPO") or values.get("GITHUB_REPOSITORY") or ""
        head = values.get("HEAD_REPO") or values.get("GITHUB_REPOSITORY") or ""
        fork = values.get("FORK_PULL_REQUEST") == "true" or head != repository
        # --wait-owned (cmux-next-dev-daily.yml's verify placement, which the
        # owned-pool rescue watches on attempt 1): minis first, as ci.yml's
        # pick. With no owned Mac free and no free, moving Blacksmith slot, a
        # same-repository run waits on the fleet, never on a stalled
        # Blacksmith queue. Other callers keep the old pick.
        state = simple_pool_picker.observe(
            token=values.get("ROUTE_TOKEN") or values.get("GH_TOKEN") or "",
            repository=repository, jobs=max(1, args.jobs), env=values, fork=fork,
            wait_owned=args.wait_owned and not fork
            and simple_pool_picker.wait_on_owned(values, head=head, repository=repository))
        usable = {label.strip() for label in args.blacksmith_labels.split(",") if label.strip()}
        if usable:
            # --blacksmith-labels (cmux-next-dev-daily.yml: its macOS jobs fall back only to
            # blacksmith-6vcpu-macos-26): a free slot on a label those jobs never run on (macOS 15)
            # is no room for them, so it must not keep --wait-owned from waiting on the fleet
            # (run 40449661622 queued on a stalled macOS 26 label behind a free macOS 15 one).
            state = dataclasses.replace(state, blacksmith=tuple(
                pool for pool in state.blacksmith if pool.label in usable))
        if classes:
            # --owned-classes (cmux-next-dev-daily.yml: std). Its verify and tip-dmg-build each download
            # the 188 MB signed app; the light pool's minis took 736-974 s for that against about 15 s on
            # a std mini (24 h to 2026-10-30), so verify ran 895 s median there against 41 s and 71 of 90
            # hit its 15 minute limit. A pool of another class is neither picked nor waited on.
            state = dataclasses.replace(state, owned=tuple(
                pool for pool in state.owned if simple_pool_picker.owned_class(pool.label) in classes))
        waiting = isinstance(state, simple_pool_picker.State) and state.wait_on_owned
        if waiting:
            # Never a label RUNNER_POOLS marks dead, even after its mark's TTL when no write cleared it.
            gone = lingering_dead(simple_pool_picker.runner_pools(values.get("RUNNER_POOLS")),
                                  dt.datetime.now(dt.timezone.utc))
            if gone:
                state = dataclasses.replace(state, blacksmith=tuple(
                    dataclasses.replace(pool, stalled=True) if pool.label in gone else pool
                    for pool in state.blacksmith))
            if state.owned_enabled and not state.owned:
                # The runners read failed (or listed none): wait on the configured owned pools.
                state = dataclasses.replace(state, owned=owned_from_slots(values, classes))
        choice = simple_pool_picker.pick(state)
        if waiting and not choice.owned:
            # --wait-owned never returns a dead or stalled Blacksmith label while an owned pool is configured:
            # it waits on the fleet instead (the owned-pool rescue watches it).
            pool = next((pool for pool in state.blacksmith if pool.label == choice.label), None)
            if pool is not None and pool.stalled:
                fleet = state.owned or owned_from_slots(values, classes)
                if fleet:
                    owned = min(fleet, key=lambda item: simple_pool_picker.owned_order(item.label))
                    choice = simple_pool_picker.Choice(
                        owned.label, f"{choice.label} is busy for now; waits on the owned label instead",
                        owned.xcode_app, True)
        print(f"pool pick: {choice.label or 'default'} ({choice.reason})", file=sys.stderr)
        print(choice.label or args.variable or SMALL_RUNNER)
        return 0
    if args.retry_of is not None:
        print(retry_runner(args.retry_of.strip(), ui=ui_run(args.test_filter)))
        return 0

    repo = env.get("GH_REPO") or env.get("GITHUB_REPOSITORY") or ""
    token = env.get("GH_TOKEN") or env.get("GITHUB_TOKEN")
    run_id = (env.get("GITHUB_RUN_ID") or "").strip()
    now = dt.datetime.now(dt.timezone.utc)

    # A run no owned pool may take (a UI filter without owned_ui) reads no runners.
    runners = read_live_runners(repo, env, args.owned if owned_target(args.test_filter, args.owned_ui) else "",
                                args.pr_xcode_app)
    # Which owned labels route (a pool, its root label): the online runners when they were read,
    # CI_OWNED_POOL_SLOTS only when they could not be (pr_runner_pool.routing_slots()).
    owned_slots = (args.owned_slots if runners is None else
                   json.dumps(pr_runner_pool.routing_slots(args.owned_slots, args.pr_xcode_app, runners)))

    def measure() -> PoolLoad | None:
        if not token or not repo:
            raise RuntimeError("GH_TOKEN and GH_REPO are required")
        idle, online = live_owned(runners, args.pr_xcode_app) or (None, None)
        return measure_load(pr_runner_pool.GitHub(token, repo), now=now,
                            exclude_run_id=int(run_id) if run_id.isdigit() else None,
                            live_owned=idle, live_online=online)

    print(resolve(
        args.requested, args.variable,
        overflow=args.overflow, order=args.order, max_queued=args.max_queued,
        owned=args.owned, owned_slots=owned_slots, pr_xcode_app=args.pr_xcode_app,
        test_filter=args.test_filter, owned_ui=args.owned_ui, queue_rounds=args.queue_rounds,
        measure=measure, now=now,
        log=lambda message: print(message, file=sys.stderr),
    ))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
