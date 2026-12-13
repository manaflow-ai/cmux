#!/usr/bin/env python3
"""Select the full macOS suite policy or the reduced PR suite policy.

The full policy permits expensive app-host shards, package tests, lag builds,
and Release lanes, subject to each lane's path routing and dependencies.
The reduced policy still runs compile admission and independently routed tests;
it is not a request to skip all tests. `full-ci` explicitly opts into the broad
policy, not normal PR validation or a generic review/merge prerequisite. Choose
coverage appropriate to the change and verify which tests actually executed.

The answer is "full" unless everything says otherwise: only a pull_request
event, under the compile-only policy, without the opt-in label, gets less.

Compile admission cannot judge a change to the test suite itself: the tests
compile and are then not run. The policy's own justification is that "with a
merge queue the full suite runs on the commit that will land", so a pull
request that edits the app-host tests and skips the suite is only safe while
that queue is in the path. This module also reports whether the diff is one
that compile admission cannot judge, so CI can refuse to call such a run
green by default rather than silently skipping the only check that applies.
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from collections.abc import Iterable
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_impact import affected_suites, changed_lines  # noqa: E402
from cmux_unit_test_shard import (  # noqa: E402
    DEFAULT_TIMINGS_PATH,
    FOCUSED_GATE_SELECTORS,
    discover_selectors,
    load_timings,
    reweight_selectors,
)
from ui_tests_dispatch import FUZZ_REGRESSIONS_SELECTOR, fuzz_regression_path  # noqa: E402

COMPILE_ONLY_POLICY = "compile-only"
FULL_SUITE_LABEL = "full-ci"
SUITE_OPT_OUT_LABEL = "no-full-ci"
UNIT_SUITE_LABEL = "unit-ci"

# Editing these runs no code under compile admission, which builds the test
# bundle and stops. Nothing else in a pull request observes them.
#
# They differ in what could observe them. `app-host unit tests` runs cmuxTests/
# against the product compile admission already built, so asking for that one
# job is enough to judge a cmuxTests/ diff. No pull request job runs
# cmuxUITests/ at all -- only the dispatch-only test-e2e lane does -- so ci.yml's
# `ui-tests` job runs that lane (through ci-ui-tests.yml) for the classes a diff changes
# (changed_ui_selectors()). A change it cannot map to classes stays a gap.
UNIT_JUDGED_PREFIXES = ("cmuxTests/",)
UNJUDGED_BY_ANY_PR_JOB_PREFIXES = ("cmuxUITests/",)
UNJUDGED_BY_COMPILE_PREFIXES = UNIT_JUDGED_PREFIXES + UNJUDGED_BY_ANY_PR_JOB_PREFIXES
# A class declaration and the first type it inherits from, attributes and
# modifiers allowed on the same line; and an extension of a type.
UI_CLASS = re.compile(
    r"^[ \t]*(?:@\w+(?:\([^)\n]*\))?\s+)*(?:(?:final|public|internal|open|private|fileprivate)\s+)*"
    r"class\s+(\w+)\s*(?:<[^>\n]*>)?\s*:\s*(\w+)", re.M)
UI_EXTENSION = re.compile(r"^[ \t]*(?:@\w+\s+)*(?:(?:public|internal|private|fileprivate)\s+)*extension\s+(\w+)\b", re.M)
# More changed classes than this is a sweep one focused run should not take,
# and the dispatch's concurrency group, which names every selector, must stay
# within GitHub's 400 characters (dispatch-focused-test.py's MAX_CONCURRENCY_GROUP):
# about 85 go to the runner label and the SHA.
MAX_UI_SELECTORS = 8
MAX_UI_FILTER_LENGTH = 300

# Measured serial test time a changed-suites run may hold. One runner executes
# it as a single batch, so it has to fit comfortably inside the batch timeout
# a normal shard's batch fits in; a larger diff takes all seven shards.
CHANGED_SUITES_BUDGET_MS = 10 * 60 * 1000

# Compile admission builds the app-host product and stops, unless it runs a
# changed-suites run itself (runs_in_admission). Restoring the product on a
# shard's runner and running tests against it happens only in `app-host unit
# tests`, so a compile-only pull request that edits that path runs none of its
# change. These are the paths that job's steps run and nothing else in a pull
# request exercises the same way; the artifact transport scripts are left out
# because ci-artifact-transport.yml runs them on their own edits.
#
# The canary only rides on a compile the pull request pays for anyway: ci.yml
# drops it when the build inputs were already compiled, which covers most of
# these paths on their own, since the fingerprint leaves them out. It never
# adds a compile just to run the canary.
MACOS_WORKFLOW_PATH = ".github/workflows/ci-macos.yml"
APP_HOST_CONSUMER_JOB = "app-host-unit-tests"
APP_HOST_CONSUMER_PATHS = (
    MACOS_WORKFLOW_PATH,  # only hunks inside APP_HOST_CONSUMER_JOB count
    "scripts/ci/app-host-isolation.sh",
    "scripts/ci/app-host-known-failures.json",
    "scripts/ci/app-host-processes.sh",
    "scripts/ci/app_host_result_accounting.py",
    "scripts/ci/app_host_test_lock.py",
    "scripts/ci/app_host_test_products.py",
    "scripts/ci/classify-app-host-test-output.py",
    "scripts/ci/cleanup-app-host-home.sh",
    "scripts/ci/cmux_unit_test_shard.py",
    "scripts/ci/collect-app-host-diagnostics.sh",
    "scripts/ci/enable-xctest-automation-mode.sh",
    "scripts/ci/enumerate-app-host-tests.sh",
    "scripts/ci/prepare-app-host-home.sh",
    "scripts/ci/relocate_package_framework_rpaths.py",
    "scripts/ci/require_selected_test_execution.sh",
    "scripts/ci/restore-app-host-test-product.sh",
    "scripts/ci/run-and-capture.sh",
    "scripts/ci/run-app-host-unit-batches.sh",
    "scripts/ci/run-app-host-xcodebuild.sh",
    "scripts/ci/run-in-console-session.sh",
    "scripts/ci/xcodebuild_noninteractive.py",
)
# What a consumer edit runs instead of seven shards: one small, pure-logic
# XCTest suite (57 tests, 62 ms measured) on the changed-suites worker. It
# proves the product restored, the app host launched, and selected tests
# executed and were accounted for, which is what a consumer edit can break.
CONSUMER_CANARY_SELECTOR = "cmuxTests/CmuxSSHURLRequestTests"

# What decides which suites share a worker and in what order they run. A new
# layout can put one suite after another that leaves state behind, and only
# running every shard shows that: #14393 took the canary, merged, and main
# failed four suites that only fail in the new order. These run every unit
# suite, as `unit-ci` does, but not the rest of the full suite.
# generate_test_timings.py is left out: no CI job runs it, and its layout
# change arrives as the timings file it writes.
SHARD_LAYOUT_PATHS = (
    MACOS_WORKFLOW_PATH,  # only shard_layout_lines() count
    "scripts/ci/cmux-unit-test-timings.json",
    "scripts/ci/cmux_unit_test_shard.py",
    "scripts/ci/run-app-host-unit-batches.sh",
)

# Paths whose effect no name search can map to a suite: the app project (it
# decides which files compile into which target), a package manifest or lock
# (it changes what every importer links), a build setting file. A diff that
# touches one runs every unit suite, as a shard layout change does, because a
# selection that guessed would be the thing a regression slipped past.
UNSURE_PATH_RE = re.compile(
    r"^(?:cmux\.xcodeproj/"
    r"|Packages/(?:macOS|Shared)/[^/]+/Package\.(?:swift|resolved)$"
    r"|Package\.(?:swift|resolved)$"
    r"|[^/]+\.xcconfig$|.*/[^/]+\.xcconfig$)"
)


def unsure_paths(paths: Iterable[str] | None) -> list[str]:
    """The changed paths the mapping cannot judge; an unreadable diff is not unsure here."""
    return [path.strip() for path in paths or () if UNSURE_PATH_RE.match(path.strip())]


def diff_needs_the_suite(paths: Iterable[str] | None) -> bool:
    """True when the diff contains changes compile admission cannot judge.

    `paths` is None when the diff could not be read, which reports True so an
    unreadable diff is never the reason a suite-only change goes unchecked.
    """
    if paths is None:
        return True
    return any(
        path.strip().startswith(UNJUDGED_BY_COMPILE_PREFIXES)
        for path in paths
    )


def wants_full_suite(event_name: str, pull_request_policy: str, labels: Iterable[str] | None) -> bool:
    """`labels` is None when they could not be read, which keeps the full suite."""
    if event_name != "pull_request":
        return True
    if pull_request_policy.strip() != COMPILE_ONLY_POLICY:
        return True
    if labels is None:
        return True
    return FULL_SUITE_LABEL in {label.strip() for label in labels}


def wants_unit_suite(
    event_name: str,
    pull_request_policy: str,
    labels: Iterable[str] | None,
    paths: Iterable[str] | None = (),
) -> bool:
    """True when this run should execute `app-host unit tests`.

    The full suite already includes them, so it implies this. Otherwise the
    diff decides: a change under cmuxTests/ is judged by exactly this job and
    by nothing compile admission does, so it selects the job itself rather
    than failing `suite-coverage` and waiting for someone to add a label that
    this module could already have derived. An unreadable diff (`paths` is
    None) runs it too. The `unit-ci` label still asks for it on any diff.

    Only this job is selected: the package tests, the lag lane, release
    admission and the Release build the full suite also unlocks cost a paid
    runner and judge nothing about a change to cmuxTests/.
    """
    if wants_full_suite(event_name, pull_request_policy, labels):
        return True
    if UNIT_SUITE_LABEL in {label.strip() for label in labels or ()}:
        return True
    if paths is None:
        return True
    return any(path.strip().startswith(UNIT_JUDGED_PREFIXES) for path in paths)


def strict_steps(workflow: str, suites: Iterable[str]) -> list[str] | None:
    """Names of the app-host steps a changed-suites run of `suites` must run.

    A suite a strict step owns (FOCUSED_GATE_SELECTORS) gets an app host and
    settings of its own from its step, so a changed-suites run runs that step
    rather than putting the suite in its shared batch.

    Any other shard step that names a suite with `-only-testing:` runs part of
    it in a way the shared batch cannot, such as the renderer memory
    regression, which skips itself unless its step sets
    CMUX_RENDERER_MEMORY_REGRESSION=1. The suite stays in the shared batch and
    that step runs too: otherwise the edited test reports "skipped" and the
    run passes without executing it.

    None when a selected strict suite has no step that names it, or when a
    step that must run cannot be selected because its `if:` does not read
    `unit_strict_steps`. The caller then runs every shard, where each such
    step runs on its own shard.
    """
    job = workflow[workflow.index("\n  app-host-unit-tests:\n") :]
    job = job[: re.search(r"\n  [A-Za-z0-9_-]+:\n", job[1:]).start() + 1]
    owners: dict[str, set[str]] = {}
    selectable: set[str] = set()
    for block in job.split("\n      - name: ")[1:]:
        name = block.split("\n", 1)[0].strip()
        condition = re.search(r"^        if: (.*)$", block, re.M)
        if condition is None or "_SHARD)" not in condition.group(1) or "!=" in condition.group(1):
            continue
        if f"contains(inputs.unit_strict_steps, '|{name}|')" in condition.group(1):
            selectable.add(name)
        for selector in FOCUSED_GATE_SELECTORS:
            if re.search(rf"\b{selector.split('/', 1)[1]}\b", block):
                owners.setdefault(selector, set()).add(name)
        for suite in re.findall(r"-only-testing:[\"']?(cmuxTests/[A-Za-z0-9_]+)", block):
            owners.setdefault(suite, set()).add(name)
    names: set[str] = set()
    for suite in suites:
        if suite in owners:
            names |= owners[suite]
        elif suite in FOCUSED_GATE_SELECTORS:
            return None
    if not names <= selectable:
        return None
    return sorted(names)


def changed_unit_selectors(
    root: Path, paths: Iterable[str] | None, diff: str | None = None
) -> list[str]:
    """Suite selectors for a unit run the diff selected, or [] for all of them.

    A pull request that edits a few tests needs those tests run, not the
    other few thousand across seven shards. An empty answer keeps the full
    unit suite: see test_impact.affected_suites(), strict_steps(), and a
    shared batch whose measured time would not fit one worker's.
    """
    if paths is None:
        return []
    suites = affected_suites(root, [path.strip() for path in paths], diff)
    if not suites:
        return []
    workflow = (root / ".github/workflows/ci-macos.yml").read_text(encoding="utf-8")
    if strict_steps(workflow, suites) is None:
        return []
    wanted = {suite.split("/", 1)[1] for suite in suites}
    selectors, _ = reweight_selectors(discover_selectors(root), load_timings(DEFAULT_TIMINGS_PATH))
    cost = sum(
        selector.weight for selector in selectors if selector.identifier.split("/")[1] in wanted
    )
    if cost > CHANGED_SUITES_BUDGET_MS:
        return []
    return suites


def reverse_unit_selectors(
    root: Path, paths: Iterable[str] | None, app_diff: str | None, already: list[str]
) -> list[str]:
    """Suites that could observe an app-source change, within what the budget has left.

    A pull request that changes Sources/ or a macOS/Shared package without
    touching cmuxTests/ otherwise runs no behavior test. reverse_test_impact.py
    names the suites whose tests mention what the diff changed; this keeps the
    ones that fit beside `already` in one changed-suites run. It only adds:
    anything it cannot judge (no diff, a selector error) adds nothing, and a
    suite that would push the run past its budget or out of the changed-suites
    lane is left out rather than turning the run into seven shards. Only
    suites the shared batch discovers are added: the selector also names
    helper types in cmuxTests/, and a selector that matches no test fails the
    run. A suite a strict step owns is left out, since that step runs apart
    from the budget. Suites with entries in app-host-known-failures.json are
    left out too: a known failure that happens to pass fails a changed-suites
    run, which is right for a suite the pull request edited and wrong for one
    it only reached.
    """
    if paths is None or app_diff is None or not app_diff.strip():
        return []
    try:
        import reverse_test_impact as reverse

        if not any(reverse.is_app_path(path.strip()) for path in paths):
            return []
        selection = reverse.select(reverse.read_root(root), app_diff)
        if not selection.reached:
            return []
        timings = load_timings(DEFAULT_TIMINGS_PATH)
        default_ms = (timings or {}).get("default_test_ms", reverse.FALLBACK_TEST_MS)
        costs = reverse.suite_costs(root, timings)
        spent = sum(costs.get(selector.split("/", 1)[1], default_ms) for selector in already)
        if spent >= CHANGED_SUITES_BUDGET_MS:
            return []
        catalog = json.loads((root / "scripts/ci/app-host-known-failures.json").read_text(encoding="utf-8"))
        known = {identifier.split("/", 1)[0] for identifier in catalog.get("tests", {})}
        workflow = (root / ".github/workflows/ci-macos.yml").read_text(encoding="utf-8")
        batch_suites = {selector.identifier.split("/")[1] for selector in discover_selectors(root)}
        data = reverse.report(selection, costs, default_ms, CHANGED_SUITES_BUDGET_MS - spent)
        chosen: list[str] = []
        for suite in data["would_run"]:
            selector = f"cmuxTests/{suite}"
            if suite in known or suite not in batch_suites or selector in already:
                continue
            steps = strict_steps(workflow, already + chosen)
            if strict_steps(workflow, already + chosen + [selector]) != steps:
                continue
            chosen.append(selector)
        return chosen
    except Exception as error:  # an addition only: never the reason a run fails
        print(f"::warning::Reverse test impact selection failed: {error!r}", file=sys.stderr)
        return []


SWEEP_APP_FILES = 8


def reverse_unsure_names(root: Path, paths: Iterable[str] | None, app_diff: str | None) -> list[str]:
    """Changed names the reverse search gave up on because too many tests mention them.

    A name `HOT_TEST_FILES` test files mention cannot say which suite observes
    it, so a diff that changes one is one the mapping is unsure about: it runs
    every unit suite rather than the few the other names reach. A name that is
    generic vocabulary (`body`, `apply`) counts too: it hides the very change a search would have followed (replayed misses in Sources/Cloud).
    """
    if paths is None or app_diff is None or not app_diff.strip():
        return []
    try:
        import reverse_test_impact as reverse

        app_files = [path for path in paths if reverse.is_app_path(path.strip()) or path.strip().startswith("CLI/")]
        if not app_files:
            return []
        if len(app_files) > SWEEP_APP_FILES:
            # A sweep reaches behavior no name search follows (replayed misses: 11 to 29 files).
            return [f"{len(app_files)} app files (more than {SWEEP_APP_FILES})"]
        selection = reverse.select(reverse.read_root(root), app_diff)
        return [f"{reverse.seed_label(seed)} ({reason})" for seed, reason in selection.dropped if reason.startswith(("hot", "generic"))]
    except Exception as error:  # unsure means more tests, never fewer
        print(f"::warning::Reverse test impact check failed: {error!r}", file=sys.stderr)
        return []


def job_lines(workflow: str, job: str) -> range | None:
    """1-based line numbers of `job` in a workflow's text, header included."""
    lines = workflow.splitlines()
    try:
        start = lines.index(f"  {job}:") + 1
    except ValueError:
        return None
    end = next(
        (
            number
            for number, line in enumerate(lines[start:], start=start + 1)
            if re.match(r"^  [A-Za-z0-9_-]+:$", line)
        ),
        len(lines) + 1,
    )
    return range(start, end)


def admission_route_lines(workflow: str) -> set[int]:
    """1-based lines of compile admission that route the product's consumers.

    Its `outputs:` block, and the CMUX_PRODUCT_RUNNER and CMUX_CI_XCODE_APP
    env the `runner` and `xcode_app` outputs read: the shards run on that pool
    and pin that Xcode (#14163).
    """
    job = job_lines(workflow, "macos-compile-admission")
    if job is None:
        return set()
    lines = workflow.splitlines()
    route: set[int] = set()
    in_outputs = False
    for number in job:
        text = lines[number - 1]
        if re.match(r"^    [A-Za-z_-]+:", text):
            in_outputs = text.startswith("    outputs:")
        if in_outputs or re.match(r"^      (CMUX_PRODUCT_RUNNER|CMUX_CI_XCODE_APP):", text):
            route.add(number)
    return route


def consumer_canary_selectors(
    root: Path, paths: Iterable[str] | None, diff: str | None
) -> list[str]:
    """[CONSUMER_CANARY_SELECTOR] when the diff edits the app-host consumer path.

    A ci-macos.yml edit counts only when one of its hunks sits inside
    `app-host unit tests` or compile admission's consumer route
    (admission_route_lines); most of that file is other jobs, which the lanes
    they define already judge. When the diff has no hunks for it, the edit
    cannot be placed and counts. An unreadable file list returns [] because
    the caller already runs every unit suite for it.
    """
    if paths is None:
        return []
    stripped = {path.strip() for path in paths}
    if stripped & set(APP_HOST_CONSUMER_PATHS[1:]):
        return [CONSUMER_CANARY_SELECTOR]
    if MACOS_WORKFLOW_PATH not in stripped:
        return []
    hunks = changed_lines(diff).get(MACOS_WORKFLOW_PATH) if diff else None
    if not hunks:
        return [CONSUMER_CANARY_SELECTOR]
    try:
        workflow = (root / MACOS_WORKFLOW_PATH).read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return [CONSUMER_CANARY_SELECTOR]
    job = job_lines(workflow, APP_HOST_CONSUMER_JOB)
    route = admission_route_lines(workflow)
    if job is None or any(line in job or line in route for line in hunks):
        return [CONSUMER_CANARY_SELECTOR]
    return []


SHARD_LAYOUT_SETTING_RE = re.compile(r"^      CMUX_APP_HOST_[A-Z_]*(SHARD|RESERVED_WALL_SECONDS):")
SHARD_MATRIX_ENTRY_RE = re.compile(r'^\s*\{"shard":')


def shard_layout_lines(workflow: str) -> set[int]:
    """1-based lines of `app-host unit tests` that lay out its shards.

    Its `strategy:` block (the shard matrix) and the job env that places a
    strict step on a shard or reserves its time there.
    """
    job = job_lines(workflow, APP_HOST_CONSUMER_JOB)
    if job is None:
        return set()
    lines = workflow.splitlines()
    layout: set[int] = set()
    in_strategy = False
    for number in job:
        text = lines[number - 1]
        if re.match(r"^    [A-Za-z_-]+:", text):
            in_strategy = text.startswith("    strategy:")
        if in_strategy or SHARD_LAYOUT_SETTING_RE.match(text):
            layout.add(number)
    return layout


def removed_shard_layout_setting(diff: str) -> bool:
    """True when a ci-macos.yml hunk removes a line that set the shard layout.

    changed_lines() reports new-side lines only, so a shard setting that an
    edit deletes or renames to another key would not show up in
    shard_layout_lines() of the new workflow.
    """
    path: str | None = None
    for line in diff.splitlines():
        if line.startswith("+++ "):
            target = line[4:].strip()
            path = target[2:] if target.startswith("b/") else None
            continue
        if line.startswith("--- "):
            continue
        if path == MACOS_WORKFLOW_PATH and line.startswith("-"):
            removed = line[1:]
            if SHARD_LAYOUT_SETTING_RE.match(removed) or SHARD_MATRIX_ENTRY_RE.match(removed):
                return True
    return False


def shard_layout_changed(root: Path, paths: Iterable[str] | None, diff: str | None) -> bool:
    """True when the diff changes how app-host unit suites are laid out over shards.

    A ci-macos.yml edit counts only when a hunk touches shard_layout_lines(),
    or when its hunks are missing and the edit cannot be placed. An unreadable
    file list returns False because the caller already runs every unit suite.
    """
    if paths is None:
        return False
    stripped = {path.strip() for path in paths}
    if stripped & set(SHARD_LAYOUT_PATHS[1:]):
        return True
    if MACOS_WORKFLOW_PATH not in stripped:
        return False
    hunks = changed_lines(diff).get(MACOS_WORKFLOW_PATH) if diff else None
    if not hunks:
        return True
    if removed_shard_layout_setting(diff):
        return True
    try:
        workflow = (root / MACOS_WORKFLOW_PATH).read_text(encoding="utf-8")
    except (OSError, UnicodeError):
        return True
    return bool(hunks & shard_layout_lines(workflow))


def runs_in_admission(
    root: Path,
    paths: Iterable[str] | None,
    diff: str | None,
    selectors: Iterable[str],
    steps: Iterable[str],
    canary: bool,
) -> bool:
    """True when compile admission should run `selectors` itself.

    The runner that just compiled the product can run a few suites in less
    time than a separate worker spends queueing, checking out and downloading
    it. It runs only the shared batch, so a suite a strict step owns keeps the
    worker, and so does any diff the consumer canary would flag: that worker is
    what a consumer edit has to prove.
    """
    selectors = list(selectors)
    if not selectors or canary or list(steps):
        return False
    return not consumer_canary_selectors(root, paths, diff)


def labels_from_event(event_path: str | Path) -> list[str] | None:
    """Read the pull request labels captured in this workflow run's event payload."""
    try:
        with Path(event_path).open(encoding="utf-8") as handle:
            payload = json.load(handle)
    except (OSError, json.JSONDecodeError, TypeError):
        return None

    if not isinstance(payload, dict):
        return None
    pull_request = payload.get("pull_request")
    if not isinstance(pull_request, dict):
        return None
    raw_labels = pull_request.get("labels")
    if not isinstance(raw_labels, list):
        return None

    labels: list[str] = []
    for raw_label in raw_labels:
        if not isinstance(raw_label, dict):
            return None
        name = raw_label.get("name")
        if not isinstance(name, str):
            return None
        labels.append(name)
    return labels


def same_repository_from_event(event_path: str | Path) -> bool:
    """Whether this run's pull request comes from a branch of the repository itself, not a fork."""
    try:
        with Path(event_path).open(encoding="utf-8") as handle:
            payload = json.load(handle)
        head = payload["pull_request"]["head"]["repo"]["full_name"]
        base = payload["repository"]["full_name"]
    except (OSError, json.JSONDecodeError, TypeError, KeyError):
        return False
    return isinstance(head, str) and isinstance(base, str) and head.casefold() == base.casefold()


def fuzz_regression_selectors(paths: Iterable[str] | None) -> list[str]:
    """The UI fuzzer's regression replays, when the diff touches what its repros exercise.

    ui_tests_dispatch.FUZZ_REGRESSION_PATHS names those paths: the sidebar,
    splits and panes, the main window's size, and the fuzzer itself. The
    `ui-tests` job runs the replays in the UI test lane (test-e2e.yml), next to
    any changed UI test classes, against the app that lane already adopts.
    """
    if any(fuzz_regression_path(path.strip()) for path in paths or ()):
        return [FUZZ_REGRESSIONS_SELECTOR]
    return []


def ui_class_graph(root: Path) -> dict[str, str]:
    """Every class cmuxUITests/ declares, mapped to the first type it inherits from."""
    parents: dict[str, str] = {}
    for file in sorted((root / "cmuxUITests").rglob("*.swift")):
        try:
            parents.update(UI_CLASS.findall(file.read_text(encoding="utf-8")))
        except (OSError, UnicodeError):
            continue
    return parents


def changed_ui_selectors(root: Path, paths: Iterable[str] | None) -> list[str] | None:
    """The UI test classes a cmuxUITests/ diff changes, as test-e2e selectors.

    A test class is one that inherits XCTestCase, directly or through a base
    class the suite declares. A changed file selects the test classes it
    declares or extends; a base class other test classes inherit selects
    those instead, since it holds no test of its own to run. A deleted file
    adds nothing. None when a changed file selects no test class (a helper or
    a resource), or when the selection is more than one focused run takes:
    no focused run judges those.
    """
    changed = [path.strip() for path in paths or () if path.strip().startswith(UNJUDGED_BY_ANY_PR_JOB_PREFIXES)]
    if not changed:
        return []
    parents = ui_class_graph(root)

    def is_test(name: str) -> bool:
        seen = set()
        while name in parents and name not in seen:
            seen.add(name)
            name = parents[name]
        return name == "XCTestCase"

    children: dict[str, list[str]] = {}
    for name, parent in parents.items():
        children.setdefault(parent, []).append(name)

    def leaves(name: str) -> list[str]:
        below = [leaf for child in sorted(children.get(name, ())) for leaf in leaves(child)]
        return below or [name]

    selectors: list[str] = []
    for path in changed:
        file = root / path
        if not file.exists():
            continue
        try:
            text = file.read_text(encoding="utf-8") if file.suffix == ".swift" else ""
        except (OSError, UnicodeError):
            return None
        # An extension of XCTestCase itself is a helper for every class.
        named = [name for name, _ in UI_CLASS.findall(text)] + [
            name for name in UI_EXTENSION.findall(text) if name != "XCTestCase"]
        tests = [leaf for name in named if is_test(name) for leaf in leaves(name)]
        if not tests:
            return None
        for name in tests:
            if f"cmuxUITests/{name}" not in selectors:
                selectors.append(f"cmuxUITests/{name}")
    if not fits_one_ui_run(selectors):
        return None
    return selectors


def fits_one_ui_run(selectors: list[str]) -> bool:
    return len(selectors) <= MAX_UI_SELECTORS and len(",".join(selectors)) <= MAX_UI_FILTER_LENGTH


def coverage_gap(
    event_name: str,
    full_suite: bool,
    paths: Iterable[str] | None,
    labels: Iterable[str] | None,
    unit_suite: bool = False,
    ui_suite: bool = False,
) -> bool:
    """True when this run skips the only check that could judge its diff.

    An explicit opt-out label records the decision on the pull request, which
    is the point: the skip stops being silent.

    `unit_suite` closes the gap only for the paths `app-host unit tests` can
    actually judge. A cmuxUITests/ diff is closed only by `ui_suite`, ci.yml's
    `ui-tests` job running the classes it changed: the full suite never
    executes cmuxUITests/, so `full-ci` does not close it.
    """
    if event_name != "pull_request":
        return False
    if labels is not None and SUITE_OPT_OUT_LABEL in {label.strip() for label in labels}:
        return False
    if paths is None:
        return not full_suite
    stripped = [path.strip() for path in paths]
    if any(path.startswith(UNJUDGED_BY_ANY_PR_JOB_PREFIXES) for path in stripped) and not ui_suite:
        return True
    if full_suite or unit_suite:
        return False
    return any(path.startswith(UNIT_JUDGED_PREFIXES) for path in stripped)


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--event-name", required=True)
    parser.add_argument("--pull-request-policy", default="")
    label_source = parser.add_mutually_exclusive_group()
    label_source.add_argument(
        "--event-path",
        help="GitHub event JSON whose pull request labels are the immutable run snapshot",
    )
    label_source.add_argument("--labels-file", help="one label per line; omit when labels could not be read")
    parser.add_argument("--github-output")
    parser.add_argument(
        "--files-from",
        help="changed paths, one per line; omit when the diff could not be read",
    )
    parser.add_argument(
        "--diff-from",
        help="`git diff -U0` of cmuxTests/ and ci-macos.yml; omit to count every line of a changed file",
    )
    parser.add_argument(
        "--app-diff-from",
        help="`git diff -U0` of Sources/, Packages/ and CLI/; adds the suites that could observe it",
    )
    parser.add_argument("--root", type=Path, default=Path.cwd())
    args = parser.parse_args(argv)

    labels = None
    if args.event_path:
        labels = labels_from_event(args.event_path)
    elif args.labels_file:
        with open(args.labels_file, encoding="utf-8") as handle:
            labels = handle.read().splitlines()

    paths = None
    if args.files_from:
        try:
            with open(args.files_from, encoding="utf-8") as handle:
                paths = handle.read().splitlines()
        except (OSError, UnicodeError):
            paths = None

    diff = None
    if args.diff_from:
        try:
            diff = Path(args.diff_from).read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            diff = None

    app_diff = None
    if args.app_diff_from:
        try:
            app_diff = Path(args.app_diff_from).read_text(encoding="utf-8", errors="replace")
        except OSError:
            app_diff = None

    full = wants_full_suite(args.event_name, args.pull_request_policy, labels)
    layout = shard_layout_changed(args.root, paths, diff)
    unsure = unsure_paths(paths)
    if unsure:
        print(f"note: {unsure[0]} cannot be mapped to suites; running every unit suite "
              f"(skipped none, {len(unsure)} unsure path(s)).", file=sys.stderr)
    layout = layout or bool(unsure) and args.event_name == "pull_request"
    unit = layout or wants_unit_suite(args.event_name, args.pull_request_policy, labels, paths)
    opted_out = SUITE_OPT_OUT_LABEL in {label.strip() for label in labels or ()}
    ui_run = args.event_name == "pull_request" and not opted_out
    class_selectors = changed_ui_selectors(args.root, paths) if ui_run else []
    # Only the changed classes judge a cmuxUITests/ diff; the replays never do.
    gap = coverage_gap(args.event_name, full, paths, labels, unit_suite=unit, ui_suite=bool(class_selectors))
    # A fork's `ui-tests` job refuses to run anything, so a fork gets no replay.
    same_repository = bool(args.event_path) and same_repository_from_event(args.event_path)
    fuzz = fuzz_regression_selectors(paths) if ui_run and same_repository else []
    ui_selectors = class_selectors or []
    if fuzz and not fits_one_ui_run(ui_selectors + fuzz):
        # The classes judge the diff; the replay is extra and gives way.
        print(f"note: {len(ui_selectors)} UI test classes fill one focused run; not adding {fuzz[0]}.",
              file=sys.stderr)
        fuzz = []
    ui_selectors = ui_selectors + fuzz
    # Only a unit run the diff asked for narrows. `full-ci` and `unit-ci` are
    # explicit requests for every suite, and a shard layout change needs every
    # suite in its new order.
    asked_for_every_suite = full or layout or UNIT_SUITE_LABEL in {label.strip() for label in labels or ()}
    hot = [] if full or args.event_name != "pull_request" else reverse_unsure_names(args.root, paths, app_diff)
    if hot:
        print(f"note: {len(hot)} changed name(s) too widely used to map to suites ({', '.join(hot[:3])}); "
              "running every unit suite (skipped none).", file=sys.stderr)
        unit = asked_for_every_suite = True
    selectors = [] if not unit or asked_for_every_suite else changed_unit_selectors(args.root, paths, diff)
    canary = False
    reached: list[str] = []
    # A narrowed run (or none yet) also takes the suites that could observe
    # the app-source change; an empty `selectors` under `unit` is already
    # every suite.
    if not asked_for_every_suite and (selectors or not unit):
        reached = reverse_unit_selectors(args.root, paths, app_diff, selectors)
        if reached:
            # Alone, these ride on a compile this run pays for, like the
            # consumer canary: a re-push of admitted inputs reuses the build
            # and drops them rather than compiling again.
            canary = not unit
            if canary:
                # Keep the consumer canary a consumer edit would have taken.
                selectors = [
                    selector for selector in consumer_canary_selectors(args.root, paths, diff)
                    if selector not in reached
                ]
            selectors = selectors + reached
            unit = True
    if not unit:
        # Nothing else asked for the unit tests, so a consumer edit takes the
        # one-suite canary rather than seven shards. ci.yml drops it again when
        # the compile is reused: it only rides on a compile this run pays for.
        selectors = consumer_canary_selectors(args.root, paths, diff)
        unit = canary = bool(selectors)
    steps: list[str] = []
    if selectors:
        workflow = (args.root / ".github/workflows/ci-macos.yml").read_text(encoding="utf-8")
        steps = strict_steps(workflow, selectors) or []
    # Suites reached this way can fill the whole budget; they take the
    # changed-suites worker rather than holding compile admission.
    in_admission = runs_in_admission(args.root, paths, diff, selectors, steps, canary or bool(reached))
    lines = [
        f"full_suite={'true' if full else 'false'}",
        f"unit_suite={'true' if unit else 'false'}",
        f"unit_selectors={' '.join(selectors)}",
        f"unit_strict_steps={''.join(f'|{step}' for step in steps) + '|' if steps else ''}",
        f"coverage_gap={'true' if gap else 'false'}",
        f"ui_selectors={' '.join(ui_selectors or ())}",
        f"unit_canary={'true' if canary else 'false'}",
        f"unit_in_admission={'true' if in_admission else 'false'}",
    ]
    for line in lines:
        print(line)
    if args.github_output:
        with open(args.github_output, "a", encoding="utf-8") as handle:
            handle.write("\n".join(lines) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
