#!/usr/bin/env python3
"""One router per push: which pull request workflows a feat-cmux-next head can affect (RFD 0023).

    pr_router.py route     in pr-router.yml's one `route` job: writes start=<JSON list of workflow files>
                           and one `<job>_*` output per routed value to $GITHUB_OUTPUT
    pr_router.py check     the manifest, the callees and pr-router.yml agree (run it by hand after an edit)
    pr_router.py explain FILE...   which workflows these changed paths would start (offline)

Every feat-cmux-next pull request head used to start each pull request workflow on its own, and each began
with a routing job of its own (a checkout, a diff, a decision) that often skipped everything after it: 22
workflows, about 13 runner-minutes a head on routing alone on 11-20. Here one small job lists the changed
files once (a blobless two-commit checkout of the merge commit: every changed path, not GitHub's first 300)
and starts, as `workflow_call` jobs of pr-router.yml, only the workflows the change can reach. A workflow it
does not start costs no runner: its caller job is skipped by `if:` and reports one skipped check under the
workflow's name.

pr_router.json lists each routed workflow ("callee") with what used to start it:
  types      the pull_request activity types it listened to;
  paths / paths-ignore
             its former pull_request path filter, GitHub's semantics (later patterns win, `!` negates),
             applied to every changed path;
  skip_docs_only
             true for a workflow that carried the shared docs-only filter (scripts/ci/docs_only_paths.py):
             a change of only prose and images does not start it;
  affects    optional, narrower: globs (same syntax) of the inputs the workflow actually reads; when given, a
             change must also touch one of them;
  areas      optional, narrower: names of [[area]] rows of docs/benches/relevance-map.toml (the CI area map:
             each changed path takes its most specific area, scripts/bench/benchlib/relevance.py). When given,
             a change must touch one of those areas, or one of its `affects` globs when both are set (the
             workflow's own files, which no area holds). A map that does not load starts the callee. The
             route job also writes areas=<JSON list of the change's areas>, or "all" when it cannot tell;
  table_jobs for the step table's workflow (pr-pipeline.yml): the jobs of ci/steps.toml it runs. It starts
             when the change routes a step of one of them (scripts/ci/ci_steps.py, each step's `inputs`);
             a table that cannot be read starts it. A job of FULL_TIER_JOBS (the `mac` job) is routed only
             on a full-tier head: a draft or idle head runs no Mac, as cmux-next.yml's path_route held;
  labels     labels whose `labeled` event starts it whatever the paths;
  land_handoff_only
             true for a workflow that starts only on a land's own heads: the `labeled` event that adds
             ready-to-land or full-ci (the land handoff), or a synchronize of a ready-to-land PR whose head
             is GitHub's base merge (land's update-branch), and the merge train's tip. The label handoff
             itself skips it unless $CI_MC_HANDOFF_LABEL_SKIP is 0 (handoff_label_skip). Any other head,
             full tier or not, skips it;
  land_affected
             true to consider the callee's paths on the affected landing tier as well as the full tier; or a list
             of globs: on the affected landing tier the callee starts only when a changed file matches one of them
             (land_affected_hit), its own paths still deciding every other tier;
  gate_producer
             true for the callee that posts a check land-judge requires for a path only the nightly compiles
             (scripts/ci/nightly_only_compile_paths.py): it also starts on a ready-to-land head held at the land-ask
             cheap tier when a changed file is in `affects` (gate_producer_held), not only at the land pulse;
  land_ask_only
             with land_affected: on the affected landing tier it starts only on the land handoff (the `labeled`
             event adding ready-to-land or full-ci, which land-judge pulses at the head it lands) and the merge
             train's tip, not on each push or base merge of a labelled PR. $CI_NIGHTLY_PR_BUILD_AT_LAND=0 starts
             it on every landing head again (land_ask_only_on);
  trunk_only true for a callee that runs on the feat-cmux-next tip instead (its own coalesced push trigger): it
             starts on no pull request unless $CI_NIGHTLY_PR_BUILD_PER_PR=1 (per_pr_on);
  post_merge_only
             true for a callee that runs on the feat-cmux-next tip after the merge (its own push trigger) and starts
             on no pull request: a PR check over 5 min that the base-red watch can judge after the merge
             (.github/pr-slow-checks.json class post_merge). $CI_PR_POST_MERGE_ONLY=0 starts it on pull requests
             again (post_merge_only_on);
  body_lines the description lines the workflow reads (`Swift-growth:`): an `edited` event whose description holds
             one, before or after the edit, starts it when a changed file reaches it, whatever the head's tier
             (body_line_edited), so a red that says "editing it re-runs this check" is true on a head not yet
             handed off to land too. The workflow's own `if:` still skips every other edit;
  draft      true for a workflow that also runs on a draft head (scripts/ci/head_tier.py's cheap tier);
             any other callee starts on a draft only with full-ci, and runs when the PR is marked ready
             for review, so every callee must listen to `ready_for_review` (`check` says so).
A `full-ci` label makes the head full tier (as ready-to-land does) and beats fast-track; its callees still
start only when a changed file reaches them, or when the changed files are unknown. A lane VM's land handoff
adds full-ci to every PR, and starting every callee for it repeated the base's push run (cmux#58044). Into feat-cmux-next
`full-ci` applies only on its own `labeled` event (head_tier.full_ci_applies; CI_FULL_CI_ONE_SHOT=0 makes it sticky).

Whatever the router cannot read (no merge commit, a git error) starts every callee the event's type allows:
it routes more, never less. Stdlib only, plus workflow_paths_cover_inputs (the one GitHub paths-glob
implementation in this tree).
"""

from __future__ import annotations

import json
import os
import re
import sys
from functools import cached_property, lru_cache
from pathlib import Path

HERE = Path(__file__).resolve().parent
# The merge train's combined tip (cmuxterm-hq tools/fleet-reconcilers/merge_train.py; standing PR #55855).
TRAIN_TIP = "lane/merge-train"
sys.path.insert(0, str(HERE))
try:  # a head whose step-table runner does not import still routes: its pipeline starts (table_steps)
    import ci_steps  # noqa: E402
except Exception:  # noqa: BLE001
    ci_steps = None
import docs_only_paths  # noqa: E402
import fast_track  # noqa: E402
import head_tier  # noqa: E402
import pr_author  # noqa: E402
from pr_merge_diff import changed_files  # noqa: E402
import workflow_paths_cover_inputs as filters  # noqa: E402

ROOT = HERE.parents[1]
# The step table's jobs that run only on a full-tier head (head_tier.py): a cheap head (a draft, a ready head before
# `ready-to-land` or `full-ci`, a base merge into an idle pull request) routes them nowhere, so pr-pipeline.yml does not
# start on it at all. mac alone was here until 11-25, so linux, web-browser and ios ran on every cheap push: about 50k
# runner-minutes a day (Leo, 2026-11-21: "de facto, im asking for 99% fewer minutes of ci time, period.").
FULL_TIER_JOBS = ("linux", "web-browser", "mac", "ios")
# The step table's jobs a pull request routes only with the `full-ci` label: the full tier (`ready-to-land`) skips them
# too, and base pushes run their suites (ci-web.yml from cmux-next-web.yml and the post-merge batch). NOW's pr_verdict
# at 2026-11-26 08:57Z: `pr router / pr pipeline / web-browser` ended 3 of the newest 20 PR verdicts. Leo,
# 2026-11-21: "help 100x ci speed ... while maintaining a partial semblance of checks. and we can infrequenrly have
# fuller checks." The repository variable CI_PR_BROWSER_FULL_CI_ONLY=0 turns this off (passed in by pr-router.yml).
FULL_CI_ONLY_JOBS = ("web-browser",)


def full_ci_only_jobs() -> tuple[str, ...]:
    """FULL_CI_ONLY_JOBS, or none when $CI_PR_BROWSER_FULL_CI_ONLY is 0."""
    return () if os.environ.get("CI_PR_BROWSER_FULL_CI_ONLY", "1").strip() == "0" else FULL_CI_ONLY_JOBS


# A land_handoff_only callee (the machine channel PR head build) skips the label handoff itself and builds only
# the merge train's tip and land's update-branch head. 13-17Z 2026-11-26: 72 of 112 PR head builds (1,769 of
# 3,002 runner-min) came from a ready-to-land or full-ci label being added, 66 of the 102 PRs built had not merged
# by 20Z, and a labeled head had fallen behind the base by its merge (0 of 18 merges squashed their own head's
# tree, #58765), so find never took those builds. yap-goblin's unlabel/relabel of ready-to-land rebuilt the same
# head up to 3 times. Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of ci time, period."
# The repository variable CI_MC_HANDOFF_LABEL_SKIP=0 turns this off (passed in by pr-router.yml).


def handoff_label_skip() -> bool:
    """Whether a land_handoff_only callee skips the label handoff ($CI_MC_HANDOFF_LABEL_SKIP, on unless 0)."""
    return os.environ.get("CI_MC_HANDOFF_LABEL_SKIP", "1").strip() != "0"


# A land_ask_only callee (nightly-pr-build.yml, the two "nightly app compile" Mac stubs) runs on the affected
# landing tier only when land asks: the handoff label and the merge train's tip. 15-21Z 2026-11-27 they were the
# 2nd and 3rd largest jobs (arm64 17.9, x86_64 17.5 runner-min per merged PR); 80% of their 11,896 runner-min was on
# PRs that had not merged by 21Z, 56% on base-merge heads of labelled PRs, 25% on pushes after the label, and 31%
# repeated an input key already compiled. Leo, 2026-11-27: "whatever we need to cut, we cut. whatever we can
# reuse, we reuse." The repository variable CI_NIGHTLY_PR_BUILD_AT_LAND=0 turns this off (passed in by pr-router.yml).


# A trunk_only callee (nightly-pr-build.yml) runs once per 30-minute window on the feat-cmux-next tip, coalesced by
# base-coalesce.yml, and base-red-watch bisects a red to name the PR. At 00Z 2026-11-28, after the land-ask cut above,
# it still took ~690 runner-min/h (~16.5k/day) on ~28 PR heads an hour, while the Nightly compiles the same
# configuration on the tip every 15 minutes. Leo: "de facto, im asking for 99% fewer minutes of ci time, period."
# The repository variable CI_NIGHTLY_PR_BUILD_PER_PR=1 starts it on pull requests again (passed in by pr-router.yml).


def per_pr_on() -> bool:
    """Whether a trunk_only callee also starts on pull requests ($CI_NIGHTLY_PR_BUILD_PER_PR, off unless 1)."""
    return os.environ.get("CI_NIGHTLY_PR_BUILD_PER_PR", "0").strip() == "1"


def post_merge_only_on() -> bool:
    """Whether a post_merge_only callee waits for the merge ($CI_PR_POST_MERGE_ONLY, on unless 0)."""
    return os.environ.get("CI_PR_POST_MERGE_ONLY", "1").strip() != "0"


def land_ask_only_on() -> bool:
    """Whether a land_ask_only callee waits for land's ask ($CI_NIGHTLY_PR_BUILD_AT_LAND, on unless 0)."""
    return os.environ.get("CI_NIGHTLY_PR_BUILD_AT_LAND", "1").strip() != "0"


def full_ci_kept(event: dict) -> bool:
    """Whether the PR asks for FULL_CI_ONLY_JOBS: `full-ci` in the payload's own label list, the label as it stands
    when GitHub sends the event. land-judge's lane-VM pulse (label_lane_pulse: full-ci added and taken off 2 s later)
    is the land handoff, as ready-to-land is (head_tier.labels_of keeps it for the tier), not a request for the
    browser suites: its `labeled` payload no longer lists full-ci, so it routes the land tier without them. After
    #58223 (2026-11-26 12:28Z) the pulse was most of what web-browser still ran: 5 of 8 sampled runs 15-17Z, about
    4-6k runner-min a day. A full-ci someone keeps on the PR is in the list and still routes them; a pulse GitHub
    sends before the take-off lands routes them too (more, never less). Leo, 2026-11-21: "de facto, im asking for
    99% fewer minutes of ci time, period."
    """
    pr = event.get("pull_request") or {}
    return FULL_CI in {str(label.get("name") or "") for label in pr.get("labels") or []}


MANIFEST = HERE / "pr_router.json"
ENTRY = ROOT / ".github" / "workflows" / "pr-router.yml"
FULL_CI = "full-ci"
# Workflows pr-router.yml calls that are not routed callees: no `start` gate, each called by a job of its own after
# another job's result. head-fail-fast.yml: pipeline-fail-fast cancels the head's other heavy runs once pr pipeline
# fails (scripts/ci/head_fail_fast.py). ci-infra-overlay.yml is shared plumbing that only stages scripts/ci for the
# router; neither has a route start gate, so `check` must not require either in the callee manifest.
NOT_ROUTED = frozenset({"head-fail-fast.yml", "ci-infra-overlay.yml"})


def load_manifest(path: Path = MANIFEST) -> dict:
    return json.loads(path.read_text())["callees"]


def matches_filter(config: dict, files: list[str]) -> bool:
    if config.get("skip_docs_only") and docs_only_paths.docs_only(files):
        return False
    if "paths" in config:
        return any(filters.admits("paths", config["paths"], f) for f in files)
    if "paths-ignore" in config:
        return any(filters.admits("paths-ignore", config["paths-ignore"], f) for f in files)
    return True


def land_affected_hit(config: dict, files: list[str] | None) -> bool:
    """Whether the callee runs on the affected landing tier for FILES: `land_affected` true, or a list of globs one
    changed file matches (unknown files: it starts). cmux-next-ui-shells.yml's paths are every CmuxNext source, a
    20 min fleet build; only the UI hosts' own files (cmux-ui-gallery among them) have no other compile before merge."""
    value = config.get("land_affected")
    if isinstance(value, list):
        return files is None or any(filters.admits("paths", value, f) for f in files)
    return bool(value)


def gate_producer_held(config: dict, decided: tuple[str, str], files: list[str] | None) -> bool:
    """Whether a `gate_producer` callee starts on a ready-to-land head held at the land-ask cheap tier: its changed
    files are known and reach the callee's affects. cmux#72697 (CEFShim/src/shim_page_scheme.mm, 2026-12-10): the
    router skipped the shim compile at every push while land-judge waited on compile_missing for the check only it
    posts."""
    return bool(config.get("gate_producer") and files and head_tier.land_ask_held(decided)
                and affects(config, files))


def affects(config: dict, files: list[str]) -> bool:
    globs = config.get("affects")
    if not globs:
        return True
    return any(filters.admits("paths", globs, f) for f in files)


AREA_MAP = ROOT / "docs/benches/relevance-map.toml"
class RoutingAreas:
    """Lazy area-map snapshot shared by selection, output and diagnostics for one route."""

    def __init__(self, path: Path | None = None):
        self.path = path or AREA_MAP

    @cached_property
    def index(self):
        try:
            bench = str(ROOT / "scripts" / "bench")
            if bench not in sys.path:
                sys.path.insert(0, bench)
            from benchlib import relevance  # noqa: PLC0415 - only area routing needs it
            index = relevance.load(self.path, steps=None)
            # This index belongs exclusively to the immutable routing snapshot. The report
            # reads the same Hit objects as selection; neither consumer mutates them.
            index.match = lru_cache(maxsize=8192)(index.match)
            return index
        except Exception:  # noqa: BLE001 - any unreadable map fails open
            return None


def area_index(path: Path | RoutingAreas | None = None):
    """The CI area map's index, or None when it does not load."""
    snapshot = path if isinstance(path, RoutingAreas) else RoutingAreas(path)
    return snapshot.index


def change_areas(files: list[str] | None, path: Path | RoutingAreas | None = None) -> list[str] | None:
    """The areas a change's paths fall in (an unmapped path takes `default:<top dir>`), or None (all) when
    the changed files or the map are unknown."""
    if files is None:
        return None
    index = area_index(path)
    if index is None:
        return None
    names = set()
    for f in files:
        hit = index.match(f)
        names.add(hit.area.name if hit.area is not None else hit.default_area)
    return sorted(names)


def area_names(path: Path | RoutingAreas | None = None) -> set[str] | None:
    index = area_index(path)
    if index is None:
        return None
    return {r.name for r in index.rules if r.kind == "area"}


def reaches(config: dict, files: list[str], path: Path | RoutingAreas | None = None) -> bool:
    """A change reaches a callee through its `affects` globs or its `areas`; an unset key does not narrow,
    and with both set either one is enough. An unreadable area map reaches it (fail open)."""
    wanted = config.get("areas")
    if not wanted:
        return affects(config, files)
    if config.get("affects") and affects(config, files):
        return True
    got = change_areas(files, path)
    return got is None or bool(set(got) & set(wanted))


_TABLE_CACHE: dict[tuple, tuple[object, str, dict[str, tuple[str, ...] | None]]] = {}


def _table_cache_key(path: Path) -> tuple[tuple, str] | None:
    """Stat-keyed signature for `ci_steps.load(path)`, or None when mocked or unreadable."""
    if (ci_steps is None
            or getattr(ci_steps.load, "__module__", None) != ci_steps.__name__
            or getattr(ci_steps.built_inputs, "__module__", None) != ci_steps.__name__):
        return None
    try:
        resolved = path.resolve()
        st = resolved.stat()
        entries_dir = resolved.parent / ci_steps.ENTRIES
        entries_sig: tuple[tuple[str, int, int, int], ...] = ()
        if entries_dir.is_dir():
            entries_sig = tuple(
                (entry.name, est.st_mtime_ns, est.st_size, est.st_ino)
                for entry in sorted(entries_dir.glob("*.toml"))
                for est in (entry.stat(),)
            )
    except OSError:
        return None
    return (str(resolved), st.st_mtime_ns, st.st_size, st.st_ino, entries_sig), str(resolved.parent.parent)


def _load_table(path: Path):
    """Load the step table, memoized in-process on file stats and built-input cache state."""
    info = _table_cache_key(path)
    if info is None:
        return ci_steps.load(path)
    key, root_str = info
    cached = _TABLE_CACHE.get(key)
    if cached is not None:
        table, cached_root, built_snap = cached
        if all(val is None or ci_steps._built_inputs.get((cached_root, name)) == val
               for name, val in built_snap.items()):
            return table
    table = ci_steps.load(path)
    built_snap = {name: ci_steps._built_inputs.get((root_str, name)) for name in ci_steps.BUILT_INPUTS}
    _TABLE_CACHE[key] = (table, root_str, built_snap)
    return table


class RoutingTable:
    """One lazy step-table snapshot and path/tier selection per route invocation.

    Underlying successful table loads are memoized by file stats and built-input cache state so
    repeated route calls in one process reuse parsed tables while mutations or mocks reload cleanly.
    A broken table is remembered for this invocation only and retains the existing fail-open
    routing (the affected jobs run and report the error themselves).
    """

    def __init__(self, path: Path | None = None):
        self.path = path
        self._table = None
        self._error: Exception | None = None
        self._routes: dict[tuple[tuple[str, ...], str], dict[str, list[str]]] = {}

    def load(self):
        if self._error is not None:
            raise self._error
        if self._table is None:
            try:
                self._table = _load_table(self.path or ci_steps.TABLE)
            except Exception as err:
                self._error = err
                raise
        return self._table

    def route(self, files: list[str], tier: str) -> dict[str, list[str]]:
        key = (tuple(files), tier)
        if key not in self._routes:
            self._routes[key] = ci_steps.route(self.load(), files, tier=tier)
        return self._routes[key]


def routing_table(table: Path | RoutingTable | None = None) -> RoutingTable:
    return table if isinstance(table, RoutingTable) else RoutingTable(table)


def table_steps(config: dict, files: list[str], table: Path | RoutingTable | None = None, full: bool = True,
                full_ci: bool = True, tier: str = "full") -> list[str] | None:
    """The steps of the callee's `table_jobs` this change routes; None when the table cannot be read. FULL: the head
    is in the full tier (else FULL_TIER_JOBS route nothing). FULL_CI: the PR carries `full-ci` (else
    full_ci_only_jobs() route nothing). TIER: the step table's tier ("pr" leaves its `tier = "push"` steps to the push run)."""
    # Any failure to read the table (a missing file, bad TOML, a wrong shape, a runner that does not import)
    # starts the pipeline, whose own run reports it: the router routes more, never less, and never fails on it.
    snapshot = routing_table(table)
    try:
        routed = snapshot.route(files, tier)
    except Exception:  # noqa: BLE001
        return None
    held = () if full_ci else full_ci_only_jobs()
    steps = [step for job in config["table_jobs"] if (full or job not in FULL_TIER_JOBS) and job not in held
             for step in routed.get(job, [])]
    # A step whose inputs are `["**"]` replaced a job that ran on every change its workflow's shared docs-only
    # filter let through (scripts/ci/docs_only_paths.py): a docs-only change alone does not start the pipeline for it.
    # `**` next to named inputs (tooling-tests-5's, which route it under --pr-scope) is still that whole-tree route.
    if files and docs_only_paths.docs_only(files):
        entries = snapshot.load().steps
        steps = [step for step in steps if "**" not in entries[step].inputs]
    return steps


def table_jobs_routed(callees: dict, files: list[str] | None, table: Path | RoutingTable | None = None,
                      full: bool = True, full_ci: bool = True, tier: str = "full") -> list[str]:
    """Which of the step table's jobs the change routes, for pr-pipeline.yml's job `if:`s: every `table_jobs` job
    when the change or the table is unknown (the router routes more, never less). FULL: the head is in the full
    tier; else no job of FULL_TIER_JOBS. FULL_CI: the PR carries `full-ci`; else no job of full_ci_only_jobs()."""
    held = () if full_ci else full_ci_only_jobs()
    jobs = [job for config in callees.values() for job in config.get("table_jobs", [])
            if (full or job not in FULL_TIER_JOBS) and job not in held]
    if files is None:
        return jobs
    try:
        routed = routing_table(table).route(files, tier)
    except Exception:  # noqa: BLE001
        return jobs
    return [job for job in jobs if routed.get(job)]


def pipeline_tier(labels: set[str]) -> str:
    """"pr": a pull request's step table leaves the `tier = "push"` steps to the push tier. "full": the `full-ci`
    label, or vars.CI_PR_PIPELINE_TIER=full (the workflow sets CI_PR_PIPELINE_TIER), runs every routed step."""
    return "full" if FULL_CI in labels or os.environ.get("CI_PR_PIPELINE_TIER") == "full" else "pr"


def body_line_edited(config: dict, event: dict) -> str:
    """The `body_lines` entry of CONFIG an `edited` EVENT's description change may move (in the new description or
    the old one, compared without case as GitHub's contains() does: the callee's own `if:` and pr-router.yml's route
    `if:` take the same edits), or "" when neither holds one or the event is no description edit. cmux#85293 (2026-12-16): the Swift logic ratchet's red asked for a `Swift-growth:` line and said
    editing the description re-runs it, but router run 49736513998 for that edit skipped the ratchet as "not handed
    off to land yet", and the lane pushed an empty commit to get a run."""
    changes = event.get("changes") or {}
    if event.get("action") != "edited" or "body" not in changes:
        return ""
    new = str((event.get("pull_request") or {}).get("body") or "").lower()
    old = str((changes.get("body") or {}).get("from") or "").lower()
    for line in config.get("body_lines") or ():
        needle = str(line).lower()
        if needle and (needle in new or needle in old):
            return str(line)
    return ""


def route_candidates(event: dict, callees: dict, files: list[str] | None,
                     draft_switch: str = "1", decided: tuple[str, str] | None = None,
                     land_update: bool = False, carried: set[str] | None = None,
                     snapshot: RoutingTable | None = None, areas: RoutingAreas | None = None
                     ) -> tuple[list[str], dict[str, str], set[str]]:
    """(callee files to start, a reason per callee, candidates for same-head reuse). DECIDED: head_tier's
    (tier, reason) when the caller read the head's facts (route mode); else the draft rule alone. LAND_UPDATE:
    the head is GitHub's base merge into a ready-to-land PR (land_update_head), for `land_handoff_only` callees.
    CARRIED: callees the red-head base merge rule keeps off (rerun_plan): they passed at the previous head."""
    tier, tier_reason = decided or head_tier.tier("pull_request", event, draft_switch)
    cheap = tier == "cheap"
    landing_affected = head_tier.land_affected((tier, tier_reason))
    pr = event.get("pull_request") or {}
    # A person's pull request lands by hand: nothing hands it to land, and land_status posts its cmux/land-tier
    # success at once (agent gates do not apply, pr_author.py), so the land rule's "not handed off" cheap tier was the
    # only tier any of its heads ran. cmux#53546 (a person's, 11-30) added MacReachabilityKind.tailscale; its every
    # router run skipped ios-link-ffi-linux.yml ("not handed off to land yet"), it merged, and the Linux FFI test
    # compile stayed red on feat-cmux-next until cmux#70795. Such a head runs the affected landing tier instead: the
    # `land_affected` callees its changed files reach, as an agent's head does when land asks.
    if (not landing_affected and tier == "cheap" and str(tier_reason).startswith(NOT_HANDED_OFF)
            and not pr_author.agent_pr(event)):
        landing_affected = True
    # Fast-track (scripts/ci/fast_track.py): a docs, plans, skills, copy or tests-only change gets the cheap tier.
    # full-ci asks for the full tier, so it beats fast-track.
    fast = False
    if (not cheap and tier != "none" and files is not None and fast_track.enabled()
            and not head_tier.full_ci_applies(event)):
        fast, fast_reason = fast_track.classify(files)
        cheap = fast
    action = str(event.get("action") or "")
    added = str((event.get("label") or {}).get("name") or "") if action == "labeled" else ""
    handoff = added in (head_tier.LAND_LABEL, FULL_CI)
    if handoff:
        # The land handoff (head_tier's land rule): the same head now runs the full tier, as when a draft is marked
        # ready, so every callee that skips a cheap head starts on it (each listens to ready_for_review). full-ci is
        # the same handoff from a lane VM, whose broker never sets ready-to-land (land-judge's land_tier asks it).
        action, added = "ready_for_review", ""
    head = pr.get("head") or {}
    train_tip = (head.get("ref") == TRAIN_TIP
                 and (head.get("repo") or {}).get("full_name") == ((pr.get("base") or {}).get("repo") or {}).get("full_name"))
    snapshot = snapshot or RoutingTable()
    areas = areas or RoutingAreas()
    start, why = [], {}
    required = set()
    for name, config in sorted(callees.items()):
        if action not in config["types"]:
            why[name] = f"does not listen to '{action}'"
            continue
        if config.get("trunk_only") and not per_pr_on():
            why[name] = ("trunk only: runs once per 30-minute window on the feat-cmux-next tip (base-red-watch bisects a "
                         "red); $CI_NIGHTLY_PR_BUILD_PER_PR=1 starts it on pull requests too")
            continue
        if config.get("post_merge_only") and post_merge_only_on():
            why[name] = ("post merge: runs on the feat-cmux-next push after the merge (.github/pr-slow-checks.json); "
                         "the base-red watch names the owner of a red; $CI_PR_POST_MERGE_ONLY=0 starts it on pull requests")
            continue
        if config.get("land_handoff_only") and train_tip and action in ("opened", "reopened", "synchronize"):
            # The merge train's combined tip is the tree its last member squashes to: the one head whose build a
            # merge can take when every member's own head is behind the base (cmux_machine_channel_pr_head.py).
            if files is None or (matches_filter(config, files) and reaches(config, files, areas)):
                start.append(name)
                required.add(name)
                why[name] = f"the merge train's tip ({TRAIN_TIP})"
            else:
                why[name] = "no changed file is one of its inputs"
            continue
        if config.get("land_handoff_only") and not handoff and not land_update:
            why[name] = (f"land handoff only: starts when {head_tier.LAND_LABEL} or {FULL_CI} is added, or on land's "
                         f"update-branch head")
            continue
        if config.get("land_handoff_only") and handoff and not land_update and handoff_label_skip():
            why[name] = (f"label handoff: the merge train's tip ({TRAIN_TIP}) and land's update-branch head build the "
                         f"tree a merge takes; $CI_MC_HANDOFF_LABEL_SKIP=0 builds here too")
            continue
        if (config.get("land_ask_only") and landing_affected and not handoff and not train_tip
                and land_ask_only_on()):
            why[name] = (f"{head_tier.LAND_AFFECTED_REASON}: starts when land asks ({head_tier.LAND_LABEL} or "
                         f"{FULL_CI} added at this head) or on the merge train's tip ({TRAIN_TIP}), not on each push; "
                         f"$CI_NIGHTLY_PR_BUILD_AT_LAND=0 starts it here too")
            continue
        if added and added in config.get("labels", []):
            start.append(name)
            required.add(name)
            why[name] = f"label '{added}' added"
            continue
        if tier == "none":
            why[name] = tier_reason
            continue
        if carried and name in carried:
            why[name] = (f"{head_tier.RERUN_REASON}: this base merge's previous head ran it green; only what was "
                         f"red there runs again ({FULL_CI} or the land runs it)")
            continue
        edited_line = body_line_edited(config, event)
        if edited_line and (files is None or (matches_filter(config, files) and reaches(config, files, areas))):
            start.append(name)
            required.add(name)
            why[name] = f"the description's `{edited_line}` line changed: it reads that line"
            continue
        gates, gate_reason = landing_gates(config, files, snapshot) if landing_affected else ([], "")
        if (name == IOS_VERDICT_CALLEE and (head_tier.land_affected((tier, tier_reason))
                                             or head_tier.land_ask_held((tier, tier_reason))) and ios_verdict_on()
                and ios_touched(files) and not ios_fast_at_land(event)):
            # A landing head on the affected tier starts no full-tier job, so without this nothing iOS compiles
            # before the merge and the base breaks for the iOS developer an hour later (IOS_VERDICT_CALLEE).
            start.append(name)
            why[name] = (f"{head_tier.LAND_AFFECTED_REASON}, iOS-affecting: the ios fast verdict alone (no table job) "
                         f"compiles the changed iOS targets before the merge")
            why[name] += f"; {gate_reason}" if gates else ""
            continue
        if gates:
            # A landing head on the affected tier otherwise starts no full-tier job. Run just the explicit
            # landing detectors, using the existing step-table subset (main's `only`).
            start.append(name)
            why[name] = f"{head_tier.LAND_AFFECTED_REASON}, {gate_reason}"
            continue
        if cheap and fast and not config.get("draft"):
            why[name] = "fast-track: runs after the merge (post-merge batch and push runs)"
            continue
        # A gate producer (pr_router.json `gate_producer`) posts the only check land-judge accepts for a path only the
        # nightly compiles. A ready-to-land head's cheap tier waits for a land pulse, and land-judge refuses
        # compile_missing before it sends one, so such a head runs the producer when its changed files reach it.
        if gate_producer_held(config, (tier, tier_reason), files):
            start.append(name)
            why[name] = f"gate producer: land-judge refuses compile_missing until it passes ({tier_reason})"
            continue
        if cheap and not config.get("draft") and not (landing_affected and land_affected_hit(config, files)):
            why[name] = ("draft: starts when marked ready for review (or with full-ci)" if pr.get("draft") is not False
                         else tier_reason)
            continue
        # A callee whose every table job is full-tier-only starts on no cheap head (a fast-track head is full tier).
        if tier != "full" and config.get("table_jobs") and set(config["table_jobs"]) <= set(FULL_TIER_JOBS):
            # The tier's own reason says what gives this head the full tier (a draft marked ready, full-ci, or the
            # land label when CI_LAND_FULL_PER_PR is on): a fixed "ready-to-land or marked ready" here sent a ready
            # pull request looking for a run its own marking could not start.
            why[name] = f"cheap tier: its jobs ({', '.join(config['table_jobs'])}) run only on the full tier: {tier_reason}"
            continue
        if files is None:
            start.append(name)
            why[name] = "changed files unknown: starts"
            continue
        if not matches_filter(config, files):
            why[name] = "its path filter admits no changed file"
            continue
        if not reaches(config, files, areas):
            why[name] = "no changed file is one of its inputs"
            continue
        if "table_jobs" in config:
            full_ci = head_tier.full_ci_applies(event) and full_ci_kept(event)
            steps = table_steps(config, files, snapshot, full=tier == "full" or full_ci, full_ci=full_ci,
                                tier=pipeline_tier(head_tier.labels_of(event)))
            if steps == []:
                why[name] = "the change routes no step of " + ", ".join(config["table_jobs"])
                continue
            start.append(name)
            why[name] = "the step table could not be read: starts" if steps is None else "routes " + ", ".join(steps)
            continue
        start.append(name)
        why[name] = "a changed file reaches it"
    return start, why, set(start) - required - SAME_HEAD_TIER_ROUTED


def apply_same_head(start: list[str], why: dict[str, str], same_head: set[str]) -> list[str]:
    """Keep off routed callees with a verified pass at this head and record why."""
    for name in same_head:
        why[name] = (f"{SAME_HEAD_RERUN_REASON}: an earlier router run at this exact head ran it green with this "
                     f"workflow file; only what was red there runs again ({FULL_CI} or "
                     f"${SAME_HEAD_RERUN_VAR}=0 runs it)")
    return [name for name in start if name not in same_head] if same_head else start


def route(event: dict, callees: dict, files: list[str] | None,
          draft_switch: str = "1", decided: tuple[str, str] | None = None,
          land_update: bool = False, carried: set[str] | None = None,
          same_head: set[str] | None = None) -> tuple[list[str], dict[str, str]]:
    """(callee files to start, a reason per callee) with any supplied same-head passes applied."""
    start, why, candidates = route_candidates(event, callees, files, draft_switch, decided, land_update, carried)
    return apply_same_head(start, why, candidates.intersection(same_head or ())), why


# The compile preflight (cmux-next-compile-preflight.yml) has no tier rule and no `start` gate: pr-router.yml calls it on
# every head the route job runs for. Its job still took a runner on every head to learn, after a checkout and a merge
# onto the live base, that most changed no web bundle input: 1,237 such no-op runs in the 6 h to 2026-11-27 10Z, about
# 780 runner-min (scripts/measure/ci140-head-minutes). Leo, 2026-11-21: "whatever we need to cut, we cut. whatever we
# can reuse, we reuse." Its pr_router.json `paths-ignore` (GitHub's filter semantics, matches_filter) names paths no web
# bundle reads; a head whose every changed path it ignores passes `web: false` and the callee's job skips. The full-ci
# label, an unknown change and any other path keep it on; the callee's never-web-check holds the list to the bundles'
# routed inputs on every head that builds.
PREFLIGHT_CALLEE = "cmux-next-compile-preflight.yml"


def preflight_web(event: dict, callees: dict, files: list[str] | None, start: list[str] | None = None,
                  exact=None) -> tuple[bool, str]:
    """(whether the compile preflight's web job runs at this head, why). START: the callees this head starts (kept for
    callers; the answer no longer depends on it). EXACT: compile_preflight.router_web (tests pass a fake)."""
    config = callees.get(PREFLIGHT_CALLEE)
    if config is None:
        return True, "no compile preflight in pr_router.json: runs"
    if FULL_CI in head_tier.labels_of(event):
        return True, f"{FULL_CI}: runs"
    if files is None:
        return True, "changed files unknown: runs"
    if not files:
        return True, "no changed file listed: runs"
    if "paths-ignore" in config and not matches_filter({"paths-ignore": config["paths-ignore"]}, files):
        return False, "every changed file is one no web bundle reads (pr_router.json paths-ignore): skips"
    # A head the preflight does not start at (tier none, a carried or same-head pass, no `affects` path) still runs the
    # callee (pr-router.yml has no start gate on it), so the same exact answer decides: its first step would build
    # nothing either. Before, this answered "runs": 20 of 27 sampled no-build web jobs (pr-router runs 2026-11-28 20Z),
    # ~55 s of runner each, for a ~3 s check here.
    if os.environ.get("CI_ROUTER_WEB_EXACT", "1") == "0":
        return True, "a changed file may reach a web bundle: runs (CI_ROUTER_WEB_EXACT=0; its first step decides)"
    # The job's own first step (compile_preflight.py web-touched), answered here; anything unread runs the job.
    try:
        if exact is None:
            import compile_preflight
            exact = compile_preflight.router_web
        web, why = exact(ROOT, files)
    except Exception as e:  # noqa: BLE001 - the router routes more, never less, and never fails on it
        return True, f"the web-touched check failed here ({type(e).__name__}: {e}): runs (its first step decides)"
    if web is None:
        return True, f"{why}: runs (its first step decides)"
    return (True, f"{why}: runs") if web else (False, f"{why}: skips")


# The same-head rerun rule (same_head_carry) keeps a callee off by leaving it out of `start`, but pr-router.yml calls
# the compile preflight on every head with no `start` gate: only `preflight_web` keeps its web job off. So a head the
# land hands over again (ready-to-land re-added, marked ready, reopened) rebuilt the web bundles it had just built
# green: 2-4 runner-min per event, three or four events per head (pr-router runs 2026-11-29 03:30Z..04:30Z,
# ~/lane-scratch/ci100k/label-dedupe-1129.md). The rule already counts the preflight among the callees it keeps off
# (SameHeadRerunTests); this makes that answer reach the web job. A tier-none head (route never reaches the rule for
# it, though the preflight still runs) is asked on its own, with the same proof: every preflight job green, a minute
# or more, its workflow file and pr-router.yml unchanged on the base since. Leo, 2026-11-21: "whatever we need to
# cut, we cut. whatever we can reuse, we reuse."
def preflight_same_head(event: dict, decided: tuple[str, str], callees: dict, same_head: set[str],
                        candidates: set[str] | None, web: tuple[bool, str], carry=None) -> tuple[bool, str]:
    """WEB (preflight_web's answer), turned off when the compile preflight passed at this exact head in an earlier
    router run. SAME_HEAD/CANDIDATES: what main's same_head_carry answered and was asked; the preflight is read again
    only when it was not asked there (a tier-none head). CARRY: same_head_carry (tests pass a fake)."""
    if not web[0] or PREFLIGHT_CALLEE not in callees:
        return web
    if head_tier.same_head_in_flight(decided):
        return False, (f"{head_tier.SAME_HEAD_IN_FLIGHT_REASON}: an earlier router run at this exact head already "
                       f"runs compile preflight: skips ({FULL_CI} or ${head_tier.SAME_HEAD_IN_FLIGHT_VAR}=0 runs it)")
    why = (f"{SAME_HEAD_RERUN_REASON}: an earlier router run at this exact head built the web bundles green with "
           f"this workflow file: skips ({FULL_CI} or ${SAME_HEAD_RERUN_VAR}=0 runs it)")
    if PREFLIGHT_CALLEE in same_head:
        return False, why
    if candidates is not None and PREFLIGHT_CALLEE in candidates:
        return web  # asked above and not proved: an earlier run was red, short, unread or a workflow moved
    carry = carry or same_head_carry
    asked = decided if decided[0] != "none" else ("pr", "the compile preflight runs at every tier")
    try:
        kept = carry(event, asked, callees, candidates={PREFLIGHT_CALLEE})
    except Exception:  # noqa: BLE001 - the router routes more, never less, and never fails on it
        return web
    return (False, why) if PREFLIGHT_CALLEE in kept else web


def same_head_routes(event: dict, decided: tuple[str, str], callees: dict,
                     candidates: set[str], web: tuple[bool, str], carry=None
                     ) -> tuple[set[str], tuple[bool, str]]:
    """Share the receipt search with the independently routed web preflight."""
    if head_tier.same_head_in_flight(decided):
        return set(), preflight_same_head(event, decided, callees, set(), None, web)
    carry = carry or same_head_carry
    ordinary = candidates if decided[0] != "none" else set()
    asked = ordinary | ({PREFLIGHT_CALLEE} if web[0] and PREFLIGHT_CALLEE in callees else set())
    if not asked:
        return set(), web
    tier = decided if decided[0] != "none" else ("pr", "the compile preflight runs at every tier")
    try:
        kept = carry(event, tier, callees, candidates=asked)
    except Exception:
        # A failed optional preflight lookup must not fail ordinary routing. Preserve
        # the original ordinary search and leave the preflight on if no proof exists.
        if asked == ordinary:
            raise
        asked = ordinary
        kept = carry(event, decided, callees, candidates=ordinary) if ordinary else set()
        if PREFLIGHT_CALLEE not in asked:
            return kept & ordinary, web
    return kept & ordinary, preflight_same_head(event, decided, callees, kept, asked, web)


# The callee whose ios fast verdict (pr-pipeline.yml ios-fast-runner, ios-fast) a landing head on the affected tier
# (head_tier.land_affected) still starts when it touches iOS: its table jobs are full-tier-only, so the hourly full
# tier rule started nothing there and `cmux/ios-fast` posted a carried success with no iOS build behind it. 11-23 to
# 11-27: about 16 iOS base-red repair commits on feat-cmux-next, culprits (#59377, #50367, #53746, #56982, #56007)
# merged with iOS skipped; one base red failed 27 PRs' `pr pipeline / ios` (#57448). Leo, 2026-11-27: "like idk if he
# just kept getting bottled on random stuff that we can juts fix fundamentally in terms of decisions and/or just
# setting up more capacity and stuff". vars.CI_IOS_FAST_VERDICT=0 turns the verdict, and this start, off.
IOS_VERDICT_CALLEE = "pr-pipeline.yml"


# vars.CI_IOS_FAST_AT_LAND=1 (unset: as before): with ready-to-land on, only the `labeled` event that hands the pull
# request to land (adding ready-to-land, or full-ci) runs the ios fast verdict, not every later push while the label
# sits (an agent's push, land's update-branch, a base merge), as CI_PR_LINUX_AT_LAND does for pr-pipeline.yml's linux.
# That event is also the one `cmux ios verify (auto)` runs on (CI_IOS_VERIFY_AT_LAND), so the build and the proof start
# together. Such a head posts `cmux/ios-fast` pending with the label-gate words (IOS_AT_LAND_PENDING; land-judge's
# land_tier.GATE_SAID): land-judge re-adds ready-to-land at the head it lands (engine.ios_fast_refusal's label_cycle),
# the same pulse CI_PR_LINUX_AT_LAND already makes there, and that event runs the verdict (a pass on the same iOS
# inputs is reused, no Mac). Nothing lands without `cmux/ios-fast` success at its head. pr pipeline / ios fast verdict
# was 1,114 runner-min in the 3 h to 2026-11-29 11Z (about 8.9k a day). Leo, 2026-11-29: "whatever we need to cut,
# we cut."
IOS_AT_LAND_VAR = "CI_IOS_FAST_AT_LAND"
IOS_AT_LAND_PENDING = ("iOS-affecting: the fast verdict runs when ready-to-land is added again at this head "
                       "(CI_IOS_FAST_AT_LAND=1; land re-adds it)")


def ios_fast_at_land(event: dict) -> bool:
    """Whether EVENT's head defers the ios fast verdict to the land handoff (IOS_AT_LAND_VAR): the switch is 1, the
    land rule applies (a ready same-repo pull request into feat-cmux-next), ready-to-land is on, and EVENT is not the
    `labeled` event adding ready-to-land or full-ci."""
    if os.environ.get(IOS_AT_LAND_VAR, "").strip() != "1" or not head_tier.land_rule_applies(event):
        return False
    if head_tier.LAND_LABEL not in head_tier.labels_of(event):
        return False
    added = str((event.get("label") or {}).get("name") or "") if event.get("action") == "labeled" else ""
    return added not in (head_tier.LAND_LABEL, FULL_CI)


def ios_fast_deferred(event: dict, start: list[str], decided: tuple[str, str] | None) -> bool:
    """Whether the ios fast verdict would have run at EVENT's head and IOS_AT_LAND_VAR defers it: the pipeline starts
    there, or the head is one route() starts the verdict alone on (the affected or land-ask tier)."""
    if not ios_fast_at_land(event):
        return False
    tiered = decided is not None and (head_tier.land_affected(decided) or head_tier.land_ask_held(decided))
    return IOS_VERDICT_CALLEE in start or tiered


# The step table's steps that mirror a nightly step (ci/steps.toml `nightly`: the notices generation) run on a landing
# head of the affected tier when the change routes them, with every input kept (ci_steps.nightly_gate_steps). 11-26 to
# 11-27: 8 nightly failures in a row from 4 causes, each found only at the nightly (#59540's IJG-licensed jpeg-encoder;
# #51044's duplicate import and #46903's shelf red, now caught by the compile preflight and app-store-shelf-pr).
# Leo, 2026-11-27: "shouldn't a build check fail beforehand fast like fast-fail is useful ci all stuff".
# vars.CI_NIGHTLY_GATE_ON_LAND=0
# turns this start off.
NIGHTLY_GATE_JOBS = ("linux",)


def nightly_gate_on() -> bool:
    return os.environ.get("CI_NIGHTLY_GATE_ON_LAND", "").strip() != "0"


# An unreadable step table used to route no nightly gate (fail open): from #67120 the route job's sparse checkout
# lacked a step's `inputs_from` file (ci/test-reads.txt), ci_steps.load raised, and every affected-tier landing ran
# only phone-speed-icount, so #67655 and #67751 merged red past next-base-red-classifier. A table that does not load
# now runs the gate jobs' whole route (fail closed); test_every_sparse_table_checkout_loads_the_table is the detector.
def table_error(table: Path | RoutingTable | None = None) -> str:
    """Why the step table does not load, or "" when it does."""
    try:
        routing_table(table).load()
    except Exception as err:  # noqa: BLE001
        return str(err) or type(err).__name__
    return ""


def nightly_gates(config: dict, files: list[str] | None, table: Path | RoutingTable | None = None) -> list[str]:
    """The nightly-mirroring steps of CONFIG's table jobs FILES route. Unknown files route every such step; an
    unreadable table routes none here, and nightly_gate_table then runs those jobs' whole route (fail closed)."""
    jobs = [job for job in config.get("table_jobs", []) if job in NIGHTLY_GATE_JOBS]
    if not jobs:
        return []
    try:
        return ci_steps.nightly_gate_steps(routing_table(table).load(), files, jobs)
    except Exception:  # noqa: BLE001
        return []


def landing_gates(config: dict, files: list[str] | None, table: Path | RoutingTable | None = None) -> tuple[list[str], str]:
    """The narrow detectors run before affected-tier landings, with their step-table inputs unchanged.

    Phone instruction budgets are an explicit PR gate (Leo: "Run them cheap and gate the PR where they're fast"),
    independent of the optional nightly mirror. Do not start the rest of the full-tier Linux suite for them.
    """
    table = routing_table(table)
    gates = nightly_gates(config, files, table) if nightly_gate_on() else []
    reasons = [f"nightly gate: runs only {', '.join(gates)}"] if gates else []
    if "linux" in config.get("table_jobs", []):
        name = "phone-speed-icount"
        try:
            step = table.load().steps.get(name)
            phone = step is not None and step.job == "linux" and ci_steps.routed(step, files)
        except Exception:  # noqa: BLE001
            # Let the runner report a broken table, rather than silently losing this required detector.
            phone = True
        if phone:
            if name not in gates:
                gates.append(name)
            reasons.append(f"phone speed gate: runs only {name}")
        broken = table_error(table)
        if broken:
            reasons = [f"step table does not load ({broken}): runs the whole {', '.join(NIGHTLY_GATE_JOBS)} route"]
    return gates, "; ".join(reasons)


def ios_verdict_on() -> bool:
    return os.environ.get("CI_IOS_FAST_VERDICT", "").strip() != "0"


def ios_touched(files: list[str] | None) -> bool:
    """Whether FILES reach anything iOS builds (ios_fast_verdict.affects); unknown or unreadable routes more."""
    if files is None:
        return True
    try:
        import ios_fast_verdict
        return ios_fast_verdict.affects(files)
    except Exception:  # noqa: BLE001 - unreadable routes more, never less
        return True


# pr-pipeline.yml's ios fast verdict runner (ios-fast-runner) took a Linux runner on every pipeline only to read the diff
# and answer run=false: 459 of them in 3 h to 05:27Z on 2026-11-28 (63 s median, 479 runner-min, about 1.9 per merged
# PR), for 90 ios fast verdict jobs. Its plan (scripts/ci/ios_fast_verdict.py plan) runs only when a changed path is
# this check's own file or one the ios-kit step routes that can change the Swift surface; affects() answers that from
# the diff here, and base_marked_paths adds a Rust file whose base text named the FFI marks (a removed uniffi export),
# so the router skips the runner exactly where its plan would say run=false. Unknown, unreadable or any error starts it.
# Leo, 2026-11-28: "de facto, im asking for 99% fewer minutes of ci time, period." vars.CI_IOS_FAST_ROUTER_SKIP=0
# starts the runner on every pipeline again.
def ios_fast_skip(files: list[str] | None, event: dict | None = None) -> tuple[bool, str]:
    """(whether pr-pipeline.yml's ios fast verdict runner skips at this head, why). EVENT: the pull_request event, for
    IOS_AT_LAND_VAR (a later push of a ready-to-land pull request skips; its status waits for the land's label)."""
    if event is not None and ios_fast_at_land(event):
        return True, (f"{IOS_AT_LAND_VAR}=1: a later push of a {head_tier.LAND_LABEL} pull request; the verdict runs "
                      f"on the {head_tier.LAND_LABEL} event land adds at the head it lands")
    if os.environ.get("CI_IOS_FAST_ROUTER_SKIP", "1").strip() == "0":
        return False, "CI_IOS_FAST_ROUTER_SKIP=0: the runner plans"
    if not files:
        return False, "changed files unknown: the runner plans"
    try:
        import ios_fast_verdict
        if ios_fast_verdict.affects(files):
            return False, "a changed path reaches an iOS target: the runner plans"
        step = ios_fast_verdict.kit_step()
        routed_rust = [p for p in files if ios_fast_verdict.rust_inner(p) and ios_fast_verdict.routes_ios(step, p)]
        if routed_rust and any(ios_fast_verdict.routes_ios(step, p)
                               for p in ios_fast_verdict.base_marked_paths(routed_rust)):
            return False, "a changed Rust file named the FFI marks at the base: the runner plans"
    except Exception as e:  # noqa: BLE001 - the router routes more, never less
        return False, f"the iOS check failed here ({type(e).__name__}): the runner plans"
    return True, "no changed path reaches an iOS target: the ios fast verdict runner skips"


def land_update_head(event: dict, callees: dict, facts: dict | None = None) -> bool:
    """Whether EVENT is a synchronize of a ready-to-land PR to a head GitHub made by merging the base
    (land's update-branch). Reuse the exact event's ancestry facts from the tier decision when known;
    otherwise read them only when some callee is `land_handoff_only`. Unreadable is no."""
    labels = head_tier.labels_of(event)
    if (event.get("action") != "synchronize" or head_tier.LAND_LABEL not in labels
            or not any(c.get("land_handoff_only") for c in callees.values())):
        return False
    # decide_with_facts already walked this exact head when its tier needed ancestry. A partial
    # result (e.g. only same_patch_green) is not an ancestry proof; retain the existing read then.
    if facts is None or not {"base_merge_only", "by_github"} <= facts.keys():
        facts = head_tier.head_facts(event) or {}
    return bool(facts.get("base_merge_only") and facts.get("by_github") is True)


# A callee or table job that passed at the previous head in less than this reruns anyway (red-head base merge rule).
RERUN_SHORT_SECONDS = 60
GREEN_JOB = frozenset({"success", "skipped"})


def caller_names(text: str) -> dict[str, list[str]]:
    """All caller prefixes per callee; split invocations must not overwrite one another's receipts."""
    names, current, name = {}, None, ""
    for line in text.splitlines():
        if m := re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line):
            current, name = m.group(1), ""
        elif current and (m := re.match(r"^    name:\s*(.+?)\s*$", line)):
            name = m.group(1).strip("'\"")
        elif current and name and (m := re.match(r"^    uses: \./\.github/workflows/([^\s@]+)\s*$", line)):
            names.setdefault(m.group(1), []).append(name)
    return names


def _seconds(job: dict) -> float | None:
    import datetime as dt
    try:
        start = dt.datetime.fromisoformat(str(job["started_at"]).replace("Z", "+00:00"))
        end = dt.datetime.fromisoformat(str(job["completed_at"]).replace("Z", "+00:00"))
    except (KeyError, TypeError, ValueError):
        return None
    return (end - start).total_seconds()


def proved(jobs: list) -> bool:
    """Whether a callee's (or table job's) jobs at the previous head passed and took RERUN_SHORT_SECONDS or more:
    each completed `success` or `skipped`, at least one `success`. A red, cancelled, unfinished, short or absent
    one reruns."""
    if not jobs or not all(isinstance(j, dict) and j.get("status") == "completed"
                           and j.get("conclusion") in GREEN_JOB for j in jobs):
        return False
    if not any(j.get("conclusion") == "success" for j in jobs):
        return False
    took = [_seconds(j) for j in jobs if j.get("conclusion") == "success"]
    return all(t is not None for t in took) and sum(took) >= RERUN_SHORT_SECONDS


def jobs_under(jobs: list, prefix: str) -> list:
    """The jobs of JOBS a caller job named PREFIX ran: the caller itself, `PREFIX / x` and `PREFIX (x)`."""
    return [j for j in jobs if isinstance(j, dict) and (str(j.get("name") or "") == prefix
            or str(j.get("name") or "").startswith(prefix + " / ")
            or str(j.get("name") or "").startswith(prefix + " ("))]


def rerun_plan(jobs: list | None, names: dict[str, list[str]], table: list[str]) -> tuple[set[str], set[str]]:
    """(callee files, table jobs) the red-head base merge rule keeps off: those whose every job passed at the
    previous head's router run (proved). JOBS: that run's jobs (the jobs API); None (unread) keeps nothing off."""
    if not isinstance(jobs, list):
        return set(), set()

    def under(prefix: str) -> list:
        return jobs_under(jobs, prefix)

    carried = {callee for callee, prefixes in names.items()
               if proved([job for prefix in prefixes for job in under(prefix)])}
    pipeline = names.get("pr-pipeline.yml", [])
    rows = {job for job in table if pipeline
            and proved([row for prefix in pipeline for row in under(f"{prefix} / {job}")])}
    return carried, rows


def router_jobs_at(runs: list | None, repo: str, token: str) -> list | None:
    """The jobs of the newest pr-router.yml run among RUNS (a commit's Actions runs), or None when there is none or
    they cannot be read whole (at most three pages of 100)."""
    newest = head_tier.newest_runs(runs)
    run = next((r for path, r in newest.items() if path.split("@")[0].endswith("/pr-router.yml")), None)
    return run_jobs(run, repo, token)


_RUN_JOBS_POOL = None


def run_jobs(run: dict | None, repo: str, token: str) -> list | None:
    """The latest attempt's jobs of Actions run RUN, or None when they cannot be read whole (three pages of 100)."""
    global _RUN_JOBS_POOL
    if not run or not re.fullmatch(r"\d+", str(run.get("id") or "")) or not token:
        return None
    import concurrent.futures
    import urllib.request
    sys.path.insert(0, str(Path(__file__).resolve().parent))
    out: list = []
    total: int | None = None
    seen: set[int] = set()
    try:
        import deadline_http
        use_pool = (
            getattr(deadline_http.request, "__module__", "") == deadline_http.__name__
            and getattr(deadline_http.request, "__name__", "") == "request"
        )
        if use_pool and _RUN_JOBS_POOL is None:
            _RUN_JOBS_POOL = deadline_http.ConnectionPool(max_per_host=4)

        def _fetch_page(page: int):
            req = urllib.request.Request(
                f"{head_tier.API}/repos/{repo}/actions/runs/{run['id']}/jobs?filter=latest&per_page=100&page={page}",
                headers={"Accept": "application/vnd.github+json", "Authorization": f"Bearer {token}",
                         "X-GitHub-Api-Version": "2022-11-28"})
            if use_pool:
                return head_tier.read_with_spares(
                    req, lambda r: _RUN_JOBS_POOL.request(r, head_tier.VERDICT_SECONDS))
            return head_tier.read_with_spares(
                req, lambda r: deadline_http.request(r, head_tier.VERDICT_SECONDS))

        def _ingest(status: int, body: bytes, hdrs) -> bool:
            nonlocal total
            if status != 200:
                from github_refusal import refusal  # noqa: PLC0415 - only a refusal needs it
                print(f"pr router: this run's jobs unread, everything stays on: HTTP {status} ({refusal(body, hdrs)})",
                      file=sys.stderr)
                return False
            data = json.loads(body)
            if not isinstance(data, dict) or not isinstance(data.get("jobs"), list):
                return False
            count = data.get("total_count")
            # A missing, shifting or over-budget count cannot prove a whole receipt.
            # In particular a run over 300 jobs cannot fit in our bounded reader:
            # stop after its first response instead of spending two more requests.
            if type(count) is not int or not 0 <= count <= 300:
                return False
            if total is None:
                total = count
            elif total != count:
                return False
            jobs = data["jobs"]
            if len(jobs) != min(100, total - len(out)):
                return False
            for job in jobs:
                ident = job.get("id") if isinstance(job, dict) else None
                if type(ident) is not int or ident <= 0 or ident in seen:
                    return False
                seen.add(ident)
            out.extend(jobs)
            return True

        status1, body1, hdrs1 = _fetch_page(1)
        if not _ingest(status1, body1, hdrs1):
            return None
        if len(out) == total:
            return out
        last_page = min(3, (total + 99) // 100)
        rest_pages = list(range(2, last_page + 1))
        if len(rest_pages) > 1:
            with concurrent.futures.ThreadPoolExecutor(max_workers=len(rest_pages)) as pool:
                rest = list(pool.map(_fetch_page, rest_pages))
        else:
            rest = [_fetch_page(p) for p in rest_pages]
        for status, body, hdrs in rest:
            if not _ingest(status, body, hdrs):
                return None
            if len(out) == total:
                return out
    except Exception:  # fail open: an unread answer keeps everything on
        return None
    return None


def caller_jobs(text: str) -> dict[str, str]:
    """{callee file: caller job id} from pr-router.yml's `uses: ./.github/workflows/X` jobs."""
    jobs, current = {}, None
    for line in text.splitlines():
        if m := re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line):
            current = m.group(1)
        elif (m := re.match(r"^    uses: \./\.github/workflows/([^\s@]+)\s*$", line)) and current:
            jobs[m.group(1)] = current
    return jobs


def check(callees: dict, entry_text: str, workflows: Path) -> list[str]:
    """What disagrees: a callee with no caller job, a caller job of no callee, a callee that is not
    `workflow_call`-able or still starts on its own for feat-cmux-next pull requests."""
    problems = []
    jobs = caller_jobs(entry_text)
    for name in callees:
        if name not in jobs:
            problems.append(f"{name}: in pr_router.json but pr-router.yml has no job that calls it")
        if not callees[name].get("draft") and "ready_for_review" not in callees[name].get("types", []):
            problems.append(f"{name}: skips drafts but does not listen to ready_for_review, so a draft marked"
                            " ready would never run it")
    table_snapshot = RoutingTable()
    for name, config in callees.items():
        if "table_jobs" in config and ci_steps is None:
            problems.append(f"{name}: scripts/ci/ci_steps.py does not import, so its table_jobs cannot be read")
        elif "table_jobs" in config:
            try:
                unknown = sorted(set(config["table_jobs"]) - set(table_snapshot.load().jobs))
            except Exception as error:  # noqa: BLE001 - any broken table is one named problem
                problems.append(f"{name}: the step table does not load: {error}")
            else:
                if unknown:
                    problems.append(f"{name}: table_jobs {unknown} are not jobs of ci/steps.toml")
    for name in jobs:
        if name not in callees and name not in NOT_ROUTED:
            problems.append(f"{name}: pr-router.yml calls it but pr_router.json does not route it")
    if any(config.get("areas") for config in callees.values()):
        known = area_names()
        for name, config in callees.items():
            if not config.get("areas"):
                continue
            if known is None:
                problems.append(f"{name}: docs/benches/relevance-map.toml does not load, so its areas cannot be read")
                continue
            unknown = sorted(set(config["areas"]) - known)
            if unknown:
                problems.append(f"{name}: areas {unknown} are not [[area]] names of docs/benches/relevance-map.toml")
    for name in callees:
        path = workflows / name
        if not path.is_file():
            problems.append(f"{name}: no such workflow")
            continue
        document = filters.load_yaml(path)
        events = filters.triggers(document)
        if "workflow_call" not in events:
            problems.append(f"{name}: has no workflow_call trigger")
        pr = events.get("pull_request")
        if "pull_request" in events:
            branches = (pr or {}).get("branches") if isinstance(pr, dict) else None
            if branches is None or "feat-cmux-next" in branches:
                problems.append(f"{name}: still starts on its own for feat-cmux-next pull requests")
    return problems


HUMAN_DESC = "A person's pull request: agent gates do not apply (scripts/ci/pr_author.py)"
# The start of head_tier.tier's land-rule reason for a ready head nobody has handed to land yet.
NOT_HANDED_OFF = "not handed off to land yet"


def land_status(event: dict, decided: tuple[str, str]) -> str:
    """The `cmux/land-tier` commit status for EVENT's head (pr-router.yml posts it): `pending` while the land rule holds
    it on the cheap tier (or idle), `success` once it runs the full tier, lands on the affected tier (the hourly
    full tier rule), or the land carry rule or the full-ci base merge carry rule carries its previous head's run
    (head_tier.carried, head_tier.full_carried) or the same-head land carry rule its own head's
    (head_tier.same_head_carried), empty where the land rule does not apply."""
    if (os.environ.get("CI_LAND_TIER", "1").strip() in ("0", "")) or not head_tier.land_rule_applies(event):
        return ""
    if not pr_author.agent_pr(event):
        return "success"
    return ("success" if decided[0] == "full" or head_tier.carried(decided) or head_tier.land_affected(decided)
            or head_tier.full_carried(decided) or head_tier.same_head_carried(decided)
            or head_tier.same_head_in_flight(decided) else "pending")


# A land tier with nothing to compile. Leo, 2026-12-08: "Ok then we should make things obvious/not have it be needed
# when it won't need a compile". cmux#77413 changed two scripts/measure files: its cheap-tier run went green, nothing
# posted cmux/land-tier anything but `pending`, and `cmux-ci merge` refused; adding ready-to-land by hand ran no job
# and turned it green six minutes later. A head every changed path of which is compile-free carries `success` at once,
# saying why; its non-compile checks run after the merge (the post-merge batch, the push tier). Anything a build can
# read, a workflow, a package's Tests, web/, workers/ and the like keeps the land tier: when unsure, it compiles.
# vars.CI_LAND_COMPILE_FREE=0 gives such a head the land tier again.
LAND_COMPILE_FREE_DESC = "Nothing here compiles (docs, plans, prose, measure or test scripts): no land tier; its checks run after the merge"
# Trees app_input_digest denies (never in the app bundle) that still compile, or publish, on their own.
COMPILING_DENIED_ROOTS = frozenset({"web", "workers", "ios", "daemon/remote", "evals", "experiments", "agent-chat",
                                    "homebrew-cmux", "scripts/fuzz", ".asc", "capture-scratch"})


def land_compile_free_on() -> bool:
    return os.environ.get("CI_LAND_COMPILE_FREE", "1").strip() != "0"


def compile_free(files: list[str] | None) -> bool:
    """Whether no changed path is one a compile reads: each is in a tree app_input_digest.deny_root denies (never
    bundled) that is not one of COMPILING_DENIED_ROOTS and not a package's Tests. False for unknown or no files."""
    if not files:
        return False
    try:
        import app_input_digest
    except ImportError:
        return False
    for path in files:
        root = app_input_digest.deny_root(path)
        if root is None or root in COMPILING_DENIED_ROOTS or app_input_digest.PACKAGE_TESTS_RE.match(path):
            return False
    return True


def land_status_compile_free(event: dict, files: list[str] | None, status: str) -> tuple[str, str]:
    """(status, description) for cmux/land-tier: an agent head held `pending` on the cheap tier whose change is
    compile_free carries `success` with LAND_COMPILE_FREE_DESC; any other answer is STATUS unchanged with no
    description (pr-router.yml then words it by state). Never turns a `success` into anything else."""
    if status == "pending" and pr_author.agent_pr(event) and land_compile_free_on() and compile_free(files):
        return "success", LAND_COMPILE_FREE_DESC
    return status, ""


def ios_status(event: dict, files: list[str] | None, start: list[str], land: str,
               decided: tuple[str, str] | None = None) -> tuple[str, str]:
    """The `cmux/ios-fast` commit status for EVENT's head (pr-router.yml posts it; the ios fast verdict's own result
    replaces a `pending` one, pr-router.yml's ios-fast-status job): ("", "") where the land rule does not apply.
    `success` at once for a head that touches nothing iOS builds (scripts/ci/ios_fast_verdict.py affects, the ios-kit
    step's inputs, the Rust crates the FFI compiles among them), so a ruleset can require it; `pending` for an
    iOS-affecting head until its verdict runs (pr-pipeline.yml's ios-fast); a head the router starts no pipeline on
    carries `success` only where cmux/land-tier does (LAND, land_status), else waits for the land handoff."""
    if not head_tier.land_rule_applies(event):
        return "", ""
    if decided is not None and head_tier.same_head_in_flight(decided):
        return "", ""
    if not pr_author.agent_pr(event) and "pr-pipeline.yml" not in start:
        return "success", HUMAN_DESC
    if not ios_verdict_on():
        return "success", "iOS fast verdict is off (vars.CI_IOS_FAST_VERDICT=0): the ios job's kit tests still run"
    if not ios_touched(files):
        return "success", "Touches nothing iOS builds (cmux-next-ios, the packages it links, the FFI's Rust crates)"
    if ios_fast_deferred(event, start, decided):
        # Never a carried success: this head is one the verdict would have built, so it waits for land's label.
        return "pending", IOS_AT_LAND_PENDING
    if "pr-pipeline.yml" in start:
        return "pending", "iOS fast verdict runs on this head: the changed iOS targets, the app and its UI tests compile"
    if land == "success":
        return "success", "Carried: no pipeline runs on this head (land tier carried from its previous head)"
    return "pending", "iOS-affecting: the fast verdict runs when ready-to-land or full-ci is added"


def ui_status(event: dict, files: list[str] | None,
              decided: tuple[str, str] | None = None) -> tuple[str, str]:
    """The `cmux/ui-proof` commit status for EVENT's head (pr-router.yml posts it; its ui-proof-status job replaces a
    `pending` one with the proof record's verdict, scripts/ci/ui_proof_verdict.py): ("", "") where the land rule does
    not apply. `success` at once for a head that changes nothing a desktop user sees, so a ruleset can require it;
    `pending` for a visual head until a look at that head is on the PR. Leo, 2026-11-27: "obviously for visuals
    we'll need to do better before getting them in but you know"."""
    if not head_tier.land_rule_applies(event):
        return "", ""
    if decided is not None and head_tier.same_head_in_flight(decided):
        return "", ""
    if not pr_author.agent_pr(event):
        return "success", HUMAN_DESC
    if os.environ.get("CI_UI_PROOF", "").strip() == "0":
        return "success", "UI proof is off (vars.CI_UI_PROOF=0)"
    try:
        import ui_proof_verdict
        need = "app" if files is None else ui_proof_verdict.affects(files)
    except Exception:  # noqa: BLE001 - unreadable routes more, never less
        need = "app"
    if not need:
        return "success", "Touches nothing a user sees (docs, copy, tests, CI, iOS has cmux/ios-fast)"
    return "pending", f"Visual change ({need}): waiting for a look at this head (cmux-ci hot-verify N --look --record)"


def plan_for(decided: tuple[str, str], facts: dict | None, callees: dict) -> tuple[set[str], set[str]]:
    """rerun_plan for this head when the red-head base merge rule reached the router: the head only merges the base
    onto a previous head where some run was not green and the router's own run there was not green either (a green
    one gave the tier `none` already). ({}, {}) when it does not apply or anything is unread."""
    if (decided[0] == "none" or not facts or facts.get("previous_green") is not False
            or not isinstance(facts.get("previous_runs"), list)):
        return set(), set()
    jobs = router_jobs_at(facts["previous_runs"], os.environ.get("GITHUB_REPOSITORY", ""),
                          os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or "")
    table = [job for config in callees.values() for job in config.get("table_jobs", [])]
    carried, rows = rerun_plan(jobs, caller_names(ENTRY.read_text()), table)
    return {c for c in carried if c in callees}, rows


# The same-head rerun rule. A new pull_request event at a head the router already ran (ready-to-land added again by
# land or a lane, reopened, marked ready, a routed edit) started every routed callee again, though the head commit
# was the same: 11,630 runner-min/day of pr-router.yml jobs reran on a commit where the same job had already passed
# (replay of 209,786 jobs, 2026-11-27T03Z..11-28T03Z, ~/lane-scratch/ci100k/cache-replay.md), 8,725 of them in a
# new router run. The same-head land carry rule (head_tier.py) only helps a head where every check is green, the
# red-head base merge rule only a base merge, and job_reuse.py runs inside a job after its runner is set up and only
# for cmux-next.yml's jobs with vars.CI_NEXT_JOB_REUSE=1. Here, before any runner starts, a callee stays off when its
# jobs passed in an earlier router run at this exact head sha (proved: every job green, a minute or more of success)
# and neither its workflow file nor pr-router.yml changed on the base since that run started (the workflow file
# blob the run used is the one this run would use). Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes of
# ci time, period." A head whose newest earlier run of the callee was red, cancelled, unfinished or short runs it
# again; anything unread runs everything. full-ci on the PR, or $CI_SAME_HEAD_RERUN_ONLY_RED=0, runs every callee.
SAME_HEAD_RERUN_VAR = "CI_SAME_HEAD_RERUN_ONLY_RED"
SAME_HEAD_RERUN_REASON = "same head rerun red only"
# pr-pipeline.yml's table jobs route their steps by the head's tier (table_steps' full flag), so a pass of the cheap
# tier's steps is not a pass of the full tier's: it is left to the rules that know the earlier tier.
SAME_HEAD_TIER_ROUTED = frozenset({"pr-pipeline.yml"})
SAME_HEAD_RUNS = 3  # earlier router runs read at one head, newest first


def same_head_applies(event: dict, switch: str = "1") -> bool:
    """Whether the same-head rerun rule can apply to EVENT before reading anything: switch on, a head sha, a head from
    this repository, and no full-ci on the PR or in this event (full-ci asks for every callee)."""
    if (switch or "1").strip() == "0":
        return False
    pr = event.get("pull_request") or {}
    head = pr.get("head") or {}
    if not re.fullmatch(r"[0-9a-f]{40}", str(head.get("sha") or "")):
        return False
    if (head.get("repo") or {}).get("full_name") != ((pr.get("base") or {}).get("repo") or {}).get("full_name"):
        return False
    added = str((event.get("label") or {}).get("name") or "") if event.get("action") == "labeled" else ""
    return FULL_CI not in head_tier.labels_of(event) and added != FULL_CI


def earlier_router_runs(runs: list | None, current: str, workflow: str = "pr-router.yml") -> list[dict] | None:
    """This head's WORKFLOW runs other than CURRENT, newest first, at most SAME_HEAD_RUNS. Completed, skipped
    workflows have no verdict to spend a slot on. None when RUNS is unread. Also used by same_head_job.py."""
    if not isinstance(runs, list):
        return None
    mine = [r for r in runs if isinstance(r, dict)
            and not (r.get("status") == "completed" and r.get("conclusion") == "skipped")
            and str(r.get("path") or "").split("@")[0].endswith(f"/{workflow}")
            and str(r.get("id") or "") != str(current) and re.fullmatch(r"\d+", str(r.get("id") or ""))]
    return sorted(mine, key=lambda r: int(r["id"]), reverse=True)[:SAME_HEAD_RUNS]


def same_head_undecided(job_lists: list[tuple[dict, list | None]], names: dict[str, list[str]],
                        callees: dict) -> set[str]:
    """The callees same_head_plan has not yet decided from JOB_LISTS (no read run in which they ran, and no unread
    run stopping the search): while this is empty, an older run's jobs cannot change the plan, so none is read."""
    out: set[str] = set()
    for callee, prefixes in names.items():
        if callee in SAME_HEAD_TIER_ROUTED or callee not in callees:
            continue
        for _, jobs in job_lists:
            if not isinstance(jobs, list):
                break
            mine = [job for prefix in prefixes for job in jobs_under(jobs, prefix)]
            if mine and not all(j.get("conclusion") == "skipped" for j in mine if isinstance(j, dict)):
                break
        else:
            out.add(callee)
    return out


def same_head_plan(job_lists: list[tuple[dict, list | None]], names: dict[str, list[str]],
                   callees: dict) -> dict[str, dict]:
    """{callee file: the earlier router run that proved it} for the callees the same-head rerun rule keeps off.
    JOB_LISTS: (run, its jobs) newest first. Per callee the newest run in which it ran (a job not skipped) decides:
    proved there keeps it off; red, cancelled, unfinished or short runs it. An unread run's jobs (None) stop the
    search for every callee not yet decided (an unread newer run may hold a red)."""
    out: dict[str, dict] = {}
    for callee, prefixes in sorted(names.items()):
        if callee in SAME_HEAD_TIER_ROUTED or callee not in callees:
            continue
        for run, jobs in job_lists:
            if not isinstance(jobs, list):
                break
            mine = [job for prefix in prefixes for job in jobs_under(jobs, prefix)]
            if not mine or all(j.get("conclusion") == "skipped" for j in mine if isinstance(j, dict)):
                continue
            if proved(mine):
                out[callee] = run
            break
    return out


def workflow_moved(repo: str, base: str, path: str, since: str, token: str) -> bool | None:
    """Whether a commit on BASE touched PATH at or after SINCE (an ISO time): the workflow file blob an earlier run
    used is no longer the one this run uses. None when unread."""
    if not (re.fullmatch(r"[\w.-]+/[\w.-]+", repo) and re.fullmatch(r"[\w./-]+", base) and since and token):
        return None
    import urllib.parse
    query = urllib.parse.urlencode({"sha": base, "path": path, "since": since, "per_page": 1})
    data = head_tier._get_json(f"{head_tier.API}/repos/{repo}/commits?{query}", token)
    return bool(data) if isinstance(data, list) else None


def same_head_carry(event: dict, decided: tuple[str, str], callees: dict, runs_reader=None, jobs_reader=None,
                    moved=None, candidates: set[str] | None = None) -> set[str]:
    """The callees the same-head rerun rule keeps off at EVENT's head (see SAME_HEAD_RERUN_VAR); set() when it does
    not apply or anything it needs is unread. The readers are head_tier.runs_at, run_jobs and workflow_moved (tests
    pass fakes). CANDIDATES: the callees whose route the rule can change (route_candidates); None is every one.
    Reads stop once the answer is known: no candidate reads nothing, an older run's jobs are read only while a
    candidate is undecided, and each (workflow file, since) is asked once."""
    if decided[0] == "none" or not same_head_applies(event, os.environ.get(SAME_HEAD_RERUN_VAR, "1")):
        return set()
    if candidates is not None:
        callees = {name: config for name, config in callees.items() if name in candidates}
        if not callees:
            return set()
    pr = event.get("pull_request") or {}
    repo = os.environ.get("GITHUB_REPOSITORY", "")
    token = os.environ.get("GH_TOKEN") or os.environ.get("GITHUB_TOKEN") or ""
    runs_reader = runs_reader or head_tier.runs_at
    jobs_reader = jobs_reader or run_jobs
    moved = moved or workflow_moved
    earlier = earlier_router_runs(runs_reader(repo, str((pr.get("head") or {}).get("sha") or ""), token),
                                  os.environ.get("GITHUB_RUN_ID", ""))
    if not earlier:
        return set()
    names = caller_names(ENTRY.read_text())
    job_lists: list[tuple[dict, list | None]] = []
    for run in earlier:
        if job_lists and not same_head_undecided(job_lists, names, callees):
            break  # every callee is decided by a newer run: an older run cannot change the plan
        jobs = jobs_reader(run, repo, token)
        job_lists.append((run, jobs))
        if jobs is None:
            break
    proved_at = same_head_plan(job_lists, names, callees)
    base = str((pr.get("base") or {}).get("ref") or "")
    asked: dict[tuple[str, str], bool | None] = {}

    def moved_once(path: str, since: str) -> bool | None:
        if (path, since) not in asked:
            asked[(path, since)] = moved(repo, base, path, since, token)
        return asked[(path, since)]

    keep: set[str] = set()
    for callee, run in proved_at.items():
        since = str(run.get("created_at") or run.get("run_started_at") or "")
        # The router is a shared prerequisite for every callee proved by this run.
        # Check it first: one changed or unreadable router invalidates all those receipts,
        # so none of their individual workflow-history reads is then necessary.
        if all(moved_once(f".github/workflows/{path}", since) is False for path in (ENTRY.name, callee)):
            keep.add(callee)
    return keep


def nightly_gate_table(callees: dict, files: list[str] | None, decided: tuple[str, str], start: list[str],
                       table: list[str], snapshot: RoutingTable | None = None) -> tuple[list[str], list[str]]:
    """(the table jobs pr-pipeline.yml starts, the steps its jobs run only): on a landing head of the affected tier
    whose change routes a nightly mirror or phone speed detector, that step's job joins TABLE and runs only those
    steps. Any other head: (TABLE, []), its jobs run their whole route."""
    if not head_tier.land_affected(decided):
        return table, []
    snapshot = snapshot or RoutingTable()
    only = [step for name, config in sorted(callees.items()) if name in start
            for step in landing_gates(config, files, snapshot)[0]]
    jobs = [job for job in NIGHTLY_GATE_JOBS if only and job not in table]
    if jobs and table_error(snapshot):
        # Fail closed: an unreadable table cannot say which gates FILES route, so the gate jobs run their whole route.
        return table + jobs, []
    return (table + jobs, only) if jobs else (table, [])


# The kit gate. cmux#72470 (2026-12-01) took every pull request off pr-pipeline.yml's `ios` and `ios macos` jobs,
# and the affected landing tier routes no table job, so CmuxMobileKit test reds landed unseen and turned
# feat-cmux-next red afterwards (StressCodex, ChatJumpToTop, WorkspacesMinuteTick and DevSwitches all landed that
# way). A landing head whose change routes ci/steps.toml ios-kit now runs the kit (ios-kit, ios-kit-macos) before
# the merge: the route's `kit` output, which pr-router.yml passes to pr-pipeline.yml.
#
# Non-iOS desktop changes inside crates transitively linked by CmuxMobileLinkFFI (cmux-rd-core app-feature
# modules, cmux-rd-ffi desktop C ABI and UI reducers, cmux-rd-proto desktop/host modules, #[cfg(test)] unit test
# files under src/, AppStoreReview prose, and cmux-tui/Cargo.toml edits that leave every FFI-inherited field,
# dependency, lint and [patch] identical) are excluded before checking ios-kit inputs (cmux#83870, #84084, #84485).
# Every manifest or diff check fails closed when unreadable.
KIT_GATE_VAR = "CI_KIT_ON_PR"
KIT_GATE_STEP = "ios-kit"
KIT_TUI_CARGO_TOML = "cmux-tui/Cargo.toml"
_KIT_RUST_UNIT_TEST = re.compile(
    r"^(?:cmux-tui/(?:crates|vendor)|cmux-next-ios/rust/crates)/[^/]+/src/(?:.+/)?(?:[^/]+_tests?\.rs|tests\.rs)$"
)
_KIT_NON_IOS_PREFIXES = (
    "cmux-next-ios/AppStoreReview/",
    # cmux-rd-core modules behind #[cfg(feature = "app")]; cmux-next-ios/rust never enables that feature.
    "cmux-tui/crates/cmux-rd-core/src/mac_screen/",
    "cmux-tui/crates/cmux-rd-core/src/rd_devices/",
    "cmux-tui/crates/cmux-rd-core/src/rd_hub/",
    # cmux-rd-ffi desktop C ABI and UI reducers; cmux-mobile-link-ffi imports only Carrier, InputChannel, Session.
    "cmux-tui/crates/cmux-rd-ffi/include/",
    "cmux-tui/crates/cmux-rd-ffi/src/ui/",
    "cmux-tui/crates/cmux-rd-ffi/src/view/",
)
_KIT_NON_IOS_EXACT = frozenset({
    "cmux-tui/crates/cmux-rd-ffi/src/bulk_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/clipboard_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/h264.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/input_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/line_reader_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/mp4.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/rb_client_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/record.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/record_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/session_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/upstream_ffi.rs",
    "cmux-tui/crates/cmux-rd-ffi/src/view_ffi.rs",
    # cmux-rd-proto desktop/host modules never imported by cmux-mobile-link, cmux-mobile-link-ffi, or receiver/session/input.
    "cmux-tui/crates/cmux-rd-proto/src/app_line.rs",
    "cmux-tui/crates/cmux-rd-proto/src/app_pane.rs",
    "cmux-tui/crates/cmux-rd-proto/src/clipboard.rs",
    "cmux-tui/crates/cmux-rd-proto/src/rd_doc.rs",
})
_KIT_DESKTOP_LIB_MODS: dict[str, frozenset[str]] = {
    "cmux-tui/crates/cmux-rd-core/src/lib.rs": frozenset({"mac_screen", "rd_devices", "rd_hub"}),
    "cmux-tui/crates/cmux-rd-ffi/src/lib.rs": frozenset({
        "bulk_ffi", "clipboard_ffi", "h264", "input_ffi", "line_reader_ffi", "mp4",
        "rb_client_ffi", "record", "record_ffi", "session_ffi", "ui", "upstream_ffi", "view", "view_ffi",
    }),
    "cmux-tui/crates/cmux-rd-proto/src/lib.rs": frozenset({"app_line", "app_pane", "clipboard", "rd_doc"}),
}
_KIT_LIB_MOD_LINE = re.compile(
    r"^(?:pub(?:\([^)]*\))?\s+)?(?:mod\s+([A-Za-z_][A-Za-z0-9_]*)|use\s+([A-Za-z_][A-Za-z0-9_]*)::\*)\s*;$"
)
_KIT_LIB_CFG_LINE = re.compile(r"^#\[cfg\([^\]]*\)\]$")


def _kit_git(root: Path, *args: str) -> str | None:
    """Run a bounded read-only git command in ROOT; None on any failure."""
    import subprocess  # noqa: PLC0415
    try:
        from ci_process_tree import run_bounded  # noqa: PLC0415
        res = run_bounded(["git", "-C", str(root), *args], capture_output=True, text=True, timeout=15)
    except Exception:  # noqa: BLE001
        try:
            res = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True, timeout=15)
        except Exception:  # noqa: BLE001
            return None
    return res.stdout if res.returncode == 0 else None


def _kit_lib_rs_desktop_only(path: str, root: Path, base_ref: str = "HEAD^1", head_ref: str = "HEAD") -> bool:
    """True only when PATH's git diff touches nothing outside desktop-only module declarations. Fails closed."""
    allowed = _KIT_DESKTOP_LIB_MODS.get(path)
    if not allowed:
        return False
    diff = _kit_git(root, "diff", "--unified=0", base_ref, head_ref, "--", path)
    if not diff:
        return False
    hunks: list[list[tuple[str, str]]] = []
    cur: list[tuple[str, str]] | None = None
    for line in diff.splitlines():
        if line.startswith("@@ "):
            cur = []
            hunks.append(cur)
        elif cur is not None and (line.startswith("+") or line.startswith("-")) and not line.startswith(("+++", "---")):
            cur.append((line[0], line[1:].strip()))
    if not hunks or not any(hunks):
        return False
    for hunk in hunks:
        for sign in ("+", "-"):
            sided = [body for s, body in hunk if s == sign]
            for idx, body in enumerate(sided):
                if not body or body.startswith("//"):
                    continue
                m = _KIT_LIB_MOD_LINE.match(body)
                if m:
                    mod_name = m.group(1) or m.group(2)
                    if mod_name not in allowed:
                        return False
                    continue
                if _KIT_LIB_CFG_LINE.match(body):
                    # A #[cfg(...)] line is desktop-only only if the next non-blank/comment line of the same sign
                    # declares one of the desktop-only modules.
                    nxt = next((b for b in sided[idx + 1:] if b and not b.startswith("//")), "")
                    nm = _KIT_LIB_MOD_LINE.match(nxt) if nxt else None
                    if not nm or (nm.group(1) or nm.group(2)) not in allowed:
                        return False
                    continue
                return False
    return True


def _kit_git_blobs(root: Path, specs: list[str]) -> dict[str, str] | None:
    """Read multiple git blobs (`ref:path`) in one `git cat-file --batch` call; None on subprocess failure."""
    import subprocess  # noqa: PLC0415
    if not specs:
        return {}
    payload = ("\n".join(specs) + "\n").encode("utf-8")
    try:
        from ci_process_tree import run_bounded  # noqa: PLC0415
        res = run_bounded(["git", "-C", str(root), "cat-file", "--batch"], input=payload,
                          capture_output=True, timeout=15)
    except Exception:  # noqa: BLE001
        try:
            res = subprocess.run(["git", "-C", str(root), "cat-file", "--batch"], input=payload,
                                 capture_output=True, timeout=15)
        except Exception:  # noqa: BLE001
            return None
    if res.returncode != 0:
        return None
    raw = res.stdout
    out: dict[str, str] = {}
    pos = 0
    for spec in specs:
        nl = raw.find(b"\n", pos)
        if nl < 0:
            return None
        header = raw[pos:nl].decode("utf-8", errors="replace")
        pos = nl + 1
        if header.endswith(" missing") or header.endswith(" ambiguous"):
            continue
        parts = header.split(" ")
        if len(parts) != 3 or parts[1] != "blob":
            return None
        size = int(parts[2])
        out[spec] = raw[pos:pos + size].decode("utf-8", errors="replace")
        pos += size + 1  # trailing LF
    return out


def _kit_ffi_cmux_tui_inherited(root: Path, ref: str) -> tuple[set[str], bool, set[str]] | None:
    """Walk CmuxMobileLinkFFI's local Cargo closure at REF with batched git reads and return
    (inherited workspace.package keys, whether any crate inherits lints, inherited workspace.dependencies names)
    for crates whose workspace root is `cmux-tui`. None on any failure (fail closed)."""
    import posixpath  # noqa: PLC0415
    try:
        import tomllib  # noqa: PLC0415
    except ModuleNotFoundError:
        return None
    tree = _kit_git(root, "ls-tree", "-r", "--full-tree", "--name-only", ref,
                    "cmux-next-ios/rust", "cmux-tui/Cargo.toml", "cmux-tui/crates", "cmux-tui/vendor")
    if tree is None:
        return None
    manifest_paths = {line for line in tree.splitlines() if line == "cmux-tui/Cargo.toml" or line.endswith("/Cargo.toml")}
    ffi_dir = "cmux-next-ios/rust/crates/cmux-mobile-link-ffi"
    if f"{ffi_dir}/Cargo.toml" not in manifest_paths:
        return None
    # Load all candidate Cargo.toml files in the two workspaces? Even cheaper: batch-load lazily per BFS wave.
    cache: dict[str, dict | None] = {}

    def load_dirs(dirs: set[str]) -> bool:
        need = [d for d in sorted(dirs) if d not in cache and f"{d}/Cargo.toml" in manifest_paths]
        if not need:
            for d in dirs:
                cache.setdefault(d, None)
            return True
        blobs = _kit_git_blobs(root, [f"{ref}:{d}/Cargo.toml" for d in need])
        if blobs is None:
            return False
        for d in need:
            raw = blobs.get(f"{ref}:{d}/Cargo.toml")
            if raw is None:
                cache[d] = None
                continue
            try:
                cache[d] = tomllib.loads(raw)
            except Exception:  # noqa: BLE001
                return False
        for d in dirs:
            cache.setdefault(d, None)
        return True

    def ws_ancestors(d: str) -> list[str]:
        out = []
        here = d
        while True:
            out.append(here)
            if here in ("", "."):
                break
            here = posixpath.dirname(here)
        return out

    def ws_root(d: str) -> str | None:
        for anc in ws_ancestors(d):
            doc = cache.get(anc)
            if doc is not None and "workspace" in doc:
                return anc
        return None

    def dep_tables(doc: dict) -> list[dict]:
        tables = [doc.get("dependencies") or {}, doc.get("build-dependencies") or {}]
        for target in (doc.get("target") or {}).values():
            tables += [(target or {}).get("dependencies") or {}, (target or {}).get("build-dependencies") or {}]
        tables += list((doc.get("patch") or {}).values())
        return tables

    packages: set[str] = set()
    roots_seen: set[str] = set()
    frontier: set[str] = {ffi_dir}
    while frontier:
        to_load: set[str] = set()
        for d in frontier:
            to_load.update(ws_ancestors(d))
        if not load_dirs(to_load):
            return None
        next_frontier: set[str] = set()
        for d in sorted(frontier):
            if d in packages:
                continue
            doc = cache.get(d)
            if doc is None:
                return None
            packages.add(d)
            wroot = ws_root(d)
            wdoc = cache.get(wroot) if wroot is not None else None
            if wroot is not None and wroot not in roots_seen:
                roots_seen.add(wroot)
                for patch in ((wdoc or {}).get("patch") or {}).values():
                    for spec in (patch or {}).values():
                        if isinstance(spec, dict) and isinstance(spec.get("path"), str):
                            nxt = posixpath.normpath(posixpath.join(wroot, spec["path"]))
                            if nxt not in packages:
                                next_frontier.add(nxt)
            inherited = ((wdoc or {}).get("workspace") or {}).get("dependencies") or {}
            for tbl in dep_tables(doc):
                for name, spec in tbl.items():
                    if not isinstance(spec, dict):
                        continue
                    if isinstance(spec.get("path"), str):
                        nxt = posixpath.normpath(posixpath.join(d, spec["path"]))
                        if nxt not in packages:
                            next_frontier.add(nxt)
                    elif spec.get("workspace") is True and wroot is not None:
                        base = inherited.get(name)
                        if isinstance(base, dict) and isinstance(base.get("path"), str):
                            nxt = posixpath.normpath(posixpath.join(wroot, base["path"]))
                            if nxt not in packages:
                                next_frontier.add(nxt)
        frontier = next_frontier

    pkg_keys: set[str] = set()
    want_lints = False
    dep_names: set[str] = set()
    for pkg in packages:
        if ws_root(pkg) != "cmux-tui":
            continue
        doc = cache.get(pkg)
        if doc is None:
            return None
        for k, v in (doc.get("package") or {}).items():
            if isinstance(v, dict) and v.get("workspace") is True:
                pkg_keys.add(k)
        if isinstance(doc.get("lints"), dict) and doc["lints"].get("workspace") is True:
            want_lints = True
        for tbl in dep_tables(doc):
            for name, spec in tbl.items():
                if isinstance(spec, dict) and spec.get("workspace") is True:
                    dep_names.add(name)
    return pkg_keys, want_lints, dep_names


def _kit_tui_cargo_toml_noop_for_ffi(root: Path, base_ref: str = "HEAD^1", head_ref: str = "HEAD") -> bool:
    """True only when cmux-tui/Cargo.toml's FFI-inherited package/lints/dependencies/[patch] are identical at BASE_REF
    and HEAD_REF (e.g., adding an unrelated desktop crate to [workspace] members or changing [profile]).
    Fast-paths in one git call when none of workspace.{package,lints,dependencies} or [patch] changed. Fails closed."""
    try:
        import tomllib  # noqa: PLC0415
    except ModuleNotFoundError:
        return False
    base_spec = f"{base_ref}:{KIT_TUI_CARGO_TOML}"
    head_spec = f"{head_ref}:{KIT_TUI_CARGO_TOML}"
    blobs = _kit_git_blobs(root, [base_spec, head_spec])
    if blobs is None or base_spec not in blobs or head_spec not in blobs:
        return False
    try:
        base_doc = tomllib.loads(blobs[base_spec])
        head_doc = tomllib.loads(blobs[head_spec])
    except Exception:  # noqa: BLE001
        return False
    if (base_doc.get("patch") or {}) != (head_doc.get("patch") or {}):
        return False
    b_ws = base_doc.get("workspace") or {}
    h_ws = head_doc.get("workspace") or {}
    b_pkg, h_pkg = b_ws.get("package") or {}, h_ws.get("package") or {}
    b_lints, h_lints = b_ws.get("lints") or {}, h_ws.get("lints") or {}
    b_deps, h_deps = b_ws.get("dependencies") or {}, h_ws.get("dependencies") or {}
    # Fast path: only members, default-members, exclude, [profile.*], etc. changed -> zero closure walk needed.
    if b_pkg == h_pkg and b_lints == h_lints and b_deps == h_deps:
        return True
    # Otherwise inspect what CmuxMobileLinkFFI's closure actually inherits from cmux-tui/Cargo.toml.
    base_inh = _kit_ffi_cmux_tui_inherited(root, base_ref)
    head_inh = _kit_ffi_cmux_tui_inherited(root, head_ref)
    if base_inh is None or head_inh is None:
        return False
    pkg_keys = base_inh[0] | head_inh[0]
    want_lints = base_inh[1] or head_inh[1]
    dep_names = base_inh[2] | head_inh[2]
    if any(b_pkg.get(k) != h_pkg.get(k) for k in pkg_keys):
        return False
    if want_lints and b_lints != h_lints:
        return False
    if any(b_deps.get(d) != h_deps.get(d) for d in dep_names):
        return False
    return True


def kit_gate_effective_files(files: list[str], root: Path = ROOT, base_ref: str = "HEAD^1", head_ref: str = "HEAD") -> list[str]:
    """FILES with provably non-iOS paths removed before checking ios-kit inputs (fail closed when unreadable)."""
    kept: list[str] = []
    for path in files:
        if path in _KIT_NON_IOS_EXACT or path.startswith(_KIT_NON_IOS_PREFIXES) or _KIT_RUST_UNIT_TEST.match(path):
            continue
        if path in _KIT_DESKTOP_LIB_MODS and _kit_lib_rs_desktop_only(path, root, base_ref, head_ref):
            continue
        if path == KIT_TUI_CARGO_TOML and _kit_tui_cargo_toml_noop_for_ffi(root, base_ref, head_ref):
            continue
        kept.append(path)
    return kept


def kit_gate(event: dict, files: list[str] | None, decided: tuple[str, str],
             table: Path | RoutingTable | None = None,
             root: Path | None = None, base_ref: str = "HEAD^1", head_ref: str = "HEAD") -> tuple[bool, str]:
    """(whether pr-pipeline.yml runs the kit jobs at EVENT's head, why). A landing head (the full tier, or the
    affected or land-ask tier) from this repository whose change routes ios-kit; unknown files or an unreadable
    table route more, never less. vars.CI_KIT_ON_PR=0 turns it off."""
    if os.environ.get(KIT_GATE_VAR, "").strip() == "0":
        return False, f"{KIT_GATE_VAR}=0"
    pr = event.get("pull_request") or {}
    head_repo = str(((pr.get("head") or {}).get("repo") or {}).get("full_name") or "")
    base_repo = str(((pr.get("base") or {}).get("repo") or {}).get("full_name") or "")
    if not head_repo or head_repo != base_repo:
        return False, "a fork's head has no owned simulator Mac"
    landing = decided[0] == "full" or head_tier.land_affected(decided) or head_tier.land_ask_held(decided)
    if not landing:
        return False, "not a landing head (the kit runs once ready-to-land or full-ci is on)"
    if files is not None:
        effective = kit_gate_effective_files(list(files), root=root or ROOT, base_ref=base_ref, head_ref=head_ref)
        if not effective:
            return False, "no changed file reaches an iOS target (non-iOS desktop Rust, unit tests, or unrelated workspace members)"
        try:
            routed = routing_table(table).route(effective, "full")
        except Exception:  # noqa: BLE001 - an unreadable table routes more, never less
            routed = {"ios": [KIT_GATE_STEP]}
        if KIT_GATE_STEP not in (routed.get("ios") or []):
            return False, "no changed file is an input of the kit tests (ios-kit)"
    return True, "a landing head that changes the kit tests' inputs: the CmuxMobileKit tests (ios-kit) run before the merge"


def kit_start(event: dict, files: list[str] | None, decided: tuple[str, str], start: list[str],
              why: dict[str, str], table: Path | RoutingTable | None = None) -> bool:
    """Run the kit gate at EVENT's head: start pr-pipeline.yml for it (once) and say why. Whether the kit runs."""
    on, reason = kit_gate(event, files, decided, table)
    if not on:
        return False
    callee = "pr-pipeline.yml"
    if callee not in start:
        start.append(callee)
        why[callee] = f"kit gate: {reason}"
    else:
        why[callee] = why.get(callee, "") + f"; kit gate: {reason}"
    return True


AREA_REPORT_ROWS = 60
AREA_REPORT_WARNINGS = 20


def area_report(files: list[str] | None, path: Path | RoutingAreas | None = None) -> tuple[list[str], list[str]]:
    """Every head's path -> area -> checks log, and one fail-open warning per changed file the area map misses.

    shadow-leo for Leo, 2026-11-28 (ask c-b8f3358600): "on every PR, log which area the paths mapped to and which
    tests/benches ran, and flag any changed file that matched NO area as a one-line fail-open warning, not a
    failure ... that list IS your map backlog". The miss is loud (an annotation on the head) and never red; a
    map that does not load says so and the head goes on. Returns (summary lines, annotation lines)."""
    if files is None:
        return ["### CI area map", "", "changed files unknown: no area report (fail open)", ""], []
    index = area_index(path)
    if index is None:
        return (["### CI area map", "", "docs/benches/relevance-map.toml does not load: no area report (fail open)", ""],
                ["::warning title=CI area map::docs/benches/relevance-map.toml does not load; no path was mapped (fail open)"])
    from benchlib import relevance  # noqa: PLC0415 - area_index put scripts/bench on sys.path
    doc = relevance.plan(index, list(files))
    by_name = {a["name"]: a for a in doc["areas"]}

    def checks(row: dict) -> str:
        got = []
        for name in (row["area"], row["unit"]):
            a = by_name.get(name) if name else None
            if a is None:
                continue
            got += [f"bench `{b}`" for b in a["benches"]] + [f"`{c}`" for c in a["run"] + a["checks"]]
            if a["tests"]:
                got.append(f"{len(a['tests'])} test(s)")
        return ", ".join(dict.fromkeys(got)) or "none"

    unmapped = doc["unmapped"]
    lines = ["### CI area map", "",
             f"{len(files)} changed file(s), {len(files) - len(unmapped)} mapped, {len(unmapped)} matched no area "
             "(docs/benches/relevance-map.toml; scripts/bench/cmux-bench for-paths prints the same)", "",
             "| path | area | unit | benches, budgets, tests |", "|---|---|---|---|"]
    for row in doc["paths"][:AREA_REPORT_ROWS]:
        lines.append(f"| `{row['path']}` | {row['area'] or '**none**'} | {row['unit'] or '-'} | {checks(row)} |")
    if len(doc["paths"]) > AREA_REPORT_ROWS:
        lines.append(f"| ... {len(doc['paths']) - AREA_REPORT_ROWS} more | | | |")
    budgets = [a for a in doc["areas"] if a.get("budget")]
    if budgets:
        lines += ["", "Budgets: " + "; ".join(f"{a['name']}: {a['budget']}" for a in budgets)]
    lines.append("")
    notes = [f"::warning file={f},title=CI area map::{f} matches no area or unit in docs/benches/relevance-map.toml; "
             f"it ran only the default checks (fail open). Add an [[area]] or run `cmux-bench for-paths --write`."
             for f in unmapped[:AREA_REPORT_WARNINGS]]
    if len(unmapped) > AREA_REPORT_WARNINGS:
        notes.append(f"::warning title=CI area map::{len(unmapped) - AREA_REPORT_WARNINGS} more changed files match no area "
                     "(see the router's summary)")
    return lines, notes


def areas_output(files: list[str] | None, areas: RoutingAreas | None = None) -> str:
    """The route job's `areas` output: the change's CI areas as a JSON list, or `all` when it cannot tell."""
    got = change_areas(files, areas)
    return "all" if got is None else json.dumps(got, separators=(',', ':'))


def write_outputs(start: list[str], why: dict[str, str], files: list[str] | None,
                  table: list[str] | None = None, status: str = "", ios: tuple[str, str] = ("", ""),
                  ui: tuple[str, str] = ("", ""), only: list[str] | None = None,
                  preflight: tuple[bool, str] = (True, ""), ios_skip: tuple[bool, str] = (False, ""),
                  land_desc: str = "", areas: RoutingAreas | None = None, kit: bool = False) -> None:
    areas = areas or RoutingAreas()
    with open(os.environ["GITHUB_OUTPUT"], "a", encoding="utf-8") as out:
        out.write(f"start={json.dumps(start, separators=(',', ':'))}\n")
        out.write(f"areas={areas_output(files, areas)}\n")
        out.write(f"table={json.dumps(table or [], separators=(',', ':'))}\n")
        out.write(f"only={' '.join(only or [])}\n")
        out.write(f"land_status={status}\n")
        out.write(f"land_status_description={land_desc}\n")
        out.write(f"ios_status={ios[0]}\n")
        out.write(f"ios_status_description={ios[1]}\n")
        out.write(f"ui_status={ui[0]}\n")
        out.write(f"ui_status_description={ui[1]}\n")
        out.write(f"preflight_web={'true' if preflight[0] else 'false'}\n")
        out.write(f"ios_fast_skip={'true' if ios_skip[0] else 'false'}\n")
        out.write(f"kit={'true' if kit else 'false'}\n")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    lines = ["### pr router", "",
             f"changed files: {len(files) if files is not None else 'unknown'}", "",
             f"compile preflight web job: {'runs' if preflight[0] else 'skips'} ({preflight[1]})", "",
             f"ios fast verdict runner: {'skips' if ios_skip[0] else 'plans'} ({ios_skip[1]})", "",
             f"kit tests (ios, ios macos): {'run' if kit else 'skip'}", "",
             "| workflow | starts | why |", "|---|---|---|"]
    lines += [f"| `{name}` | {'yes' if name in start else 'no'} | {reason} |" for name, reason in sorted(why.items())]
    try:
        report, notes = area_report(files, areas)
    except Exception as err:  # noqa: BLE001 - the area report never fails a route
        report, notes = [], [f"::warning title=CI area map::area report failed ({type(err).__name__}: {err}); fail open"]
    lines += [""] + report
    text = "\n".join(lines) + "\n"
    print(text)
    for note in notes:
        print(note)
    if summary:
        with open(summary, "a", encoding="utf-8") as f:
            f.write(text)


def main(argv: list[str]) -> int:
    mode = argv[1] if len(argv) > 1 else ""
    callees = load_manifest()
    if mode == "route":
        event = json.loads(Path(os.environ["GITHUB_EVENT_PATH"]).read_text())
        files = changed_files()
        decided, facts = head_tier.decide_with_facts("pull_request", event)
        carried, rows = plan_for(decided, facts, callees)
        # The same-head rerun rule: callees that passed in an earlier router run at this exact head stay off. Its
        # passes are this head's own, so it holds no land status (as the base merge rule's previous-head ones do).
        land_update = land_update_head(event, callees, facts)
        snapshot = RoutingTable()
        areas = RoutingAreas()
        start, why, candidates = route_candidates(event, callees, files, decided=decided,
                                                   land_update=land_update, carried=carried, snapshot=snapshot, areas=areas)
        same_head, web = same_head_routes(event, decided, callees, candidates,
                                          preflight_web(event, callees, files, start))
        start = apply_same_head(start, why, same_head)
        labels = head_tier.labels_of(event)
        full = decided[0] == "full" or FULL_CI in labels
        table = [job for job in table_jobs_routed(callees, files, snapshot, full=full,
                                                  full_ci=full_ci_kept(event),
                                                  tier=pipeline_tier(labels)) if job not in rows]
        table, only = nightly_gate_table(callees, files, decided, start, table, snapshot)
        kit = kit_start(event, files, decided, start, why, snapshot)
        if rows:
            why["pr-pipeline.yml"] = why.get("pr-pipeline.yml", "") + (
                f" (table jobs that ran green at the previous head stay off: {', '.join(sorted(rows))})")
        status = land_status(event, decided)
        # A rerun of the red-head base merge rule leaves the land tier to come (pending); the full-ci base merge carry
        # rule's rerun is the land tier itself, on the label land pulsed, so it keeps success (else land pulses again).
        held = (carried or rows) and not head_tier.full_rerun(decided)
        status = "pending" if status and held and pr_author.agent_pr(event) else status
        status, land_desc = land_status_compile_free(event, files, status)
        write_outputs(start, why, files, table, status, ios_status(event, files, start, status, decided),
                      ui_status(event, files, decided), only, web,
                      ios_fast_skip(files, event), land_desc, areas, kit)
        return 0
    if mode == "check":
        problems = check(callees, ENTRY.read_text(), ENTRY.parent)
        for p in problems:
            print(p, file=sys.stderr)
        print(f"pr router: {len(callees)} callees, {len(problems)} problems")
        return 1 if problems else 0
    if mode == "explain":
        files = argv[2:]
        start, why = route({"action": "synchronize", "pull_request": {}}, callees, files)
        for name, reason in sorted(why.items()):
            print(f"{'START' if name in start else 'skip '} {name}: {reason}")
        return 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
