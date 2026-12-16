#!/usr/bin/env python3
"""Ownership for the workflow-guard-tests Linux matrix.

Step ownership is read from ci-guards.yml itself: each step's
`if: ${{ matrix.group == '<group>' }}` names its group, and every path the
step's `run:` executes directly belongs to that group. Only inputs a step reads
indirectly are listed by hand in PATH_OWNERS.

Nothing here is a second copy of the workflow, so two pull requests that each
pass on their own cannot combine into a manifest that disagrees with it.

Unknown paths deliberately return None so the caller can fail open to every
group, and a workflow this module cannot read fails open to every group.
"""

from __future__ import annotations

import re
from functools import lru_cache
from pathlib import Path

import sys  # noqa: E402

sys.path.insert(0, str(Path(__file__).resolve().parent))  # this script's siblings, under `python3 -I` too
import workload_entrypoints  # noqa: E402


GUARD_WORKFLOW = Path(__file__).resolve().parents[2] / ".github/workflows/ci-guards.yml"
GUARD_JOB = "workflow-guard-tests"
# A path a step runs directly, such as `python3 tests/x.py` or `./scripts/y.sh`.
DIRECT_PATH = re.compile(r"(?:\./)?((?:tests(?:_v2)?|scripts|ios/tests)/[A-Za-z0-9_./-]+)")
GROUP_CONDITION = re.compile(r"\$\{\{\s*(?:!cancelled\(\)\s*&&\s*)?matrix\.group\s*==\s*'([^']+)'\s*(?:&&\s*steps\.fast-guard\.outputs\.skip\s*!=\s*'true'\s*)?\}\}")
# A guard job gates itself on the route that selects it, so the workflow also
# names which route owns which job.
ROUTE_CONDITION = re.compile(r"\$\{\{ inputs\.([A-Za-z0-9_]+) == 'true' \}\}")
JOB_HEADER = re.compile(r"  ([A-Za-z0-9_-]+):\s*$")

GROUPS = (
    "preflight",
    "preflight-agent-chat",
    "ci",
    "app-host-execution",
    "app-host-watchdog",
    "app-host-cache",
    "release-ios",
    "release-notary",
    "release-tooling",
    "quality-sharding",
    "quality-runtime",
    "quality-determinism",
)

# Inputs a guard step reads without naming them in its `run:` (a script a test
# imports, a working-directory, a submodule). Paths a step runs directly are
# derived from ci-guards.yml by direct_path_owners() and need no entry here.
PATH_OWNERS = {
    # The What's New and release-notes tests in release-notary import or run these.
    "scripts/whats-new/digest.py": frozenset(("release-notary",)),
    "scripts/whats-new/validate.py": frozenset(("release-notary",)),
    "scripts/whats-new/community.py": frozenset(("release-notary",)),
    "scripts/cmux-next/release-notes.py": frozenset(("release-notary",)),
    # test_ci_runner_capability_resolver.py reads the capability map, the
    # resolver it imports, the reusable workflow that publishes the map, and
    # the one workflow wired to consume it.
    ".github/runners.json": frozenset(("ci",)),
    # check-single-host-fallbacks.py (advisory in CI) reads every workflow's runs-on against this declaration.
    ".github/single-host-fallbacks.json": frozenset(("ci",)),
    ".github/workflows/ios-app-store.yml": frozenset(("ci",)),
    "cmux-next-ios/scripts/asc_ensure_signing.py": frozenset(("ci",)),
    # test_runner_routing_table.py imports the routing check and reads every
    # workflow's runs-on against .github/runners.json.
    "scripts/ci/runner_routing_table.py": frozenset(("ci",)),
    # hosted_light_policy.py (the light-job credential guard, out of the routing table for RFD 0106 R3)
    # reads every workflow against .github/runners.json too.
    "scripts/ci/hosted_light_policy.py": frozenset(("ci",)),

    # test_ci_upload_artifact_retention.py reads its allowlist.
    "tests/upload_artifact_retention_allowlist.json": frozenset(("ci",)),
    # ... and the retention classes and their writer (hq#11721 row 8).
    ".github/artifact-retention.json": frozenset(("ci",)),
    "scripts/ci/artifact_retention.py": frozenset(("ci",)),
    ".github/workflows/ci-health-report.yml": frozenset(("ci",)),
    ".github/workflows/required-checks-drift.yml": frozenset(("ci",)),
    # Many groups load the two reusable workflows with yaml.safe_load rather
    # than naming them in a `run:`, so every group observes an edit to them.
    ".github/workflows/ci-macos.yml": frozenset(GROUPS),
    ".github/workflows/ci-web.yml": frozenset(GROUPS),
    ".github/workflows/web-complexity.yml": frozenset(("ci",)),
    "scripts/ci/publish_pr_merge_tree.py": frozenset(("ci",)),
    ".github/workflows/feature-flag-review-drift.yml": frozenset(("ci",)),
    "tests/test_feature_flag_review_drift_issue.py": frozenset(("ci",)),
    ".github/review-fabric-policy.json": frozenset(("preflight",)),
    ".github/review-fabric.md": frozenset(("preflight",)),
    ".github/scripts/review_fabric.py": frozenset(("preflight",)),
    ".github/workflows/ios-testflight.yml": frozenset(("preflight", "ci", "release-ios")),
    "ghostty": frozenset(("release-tooling",)),
    "ios/scripts/fetch-testflight-notes-history.sh": frozenset(("release-ios",)),
    "ios/scripts/upload-testflight.sh": frozenset(("release-ios",)),
    # test_ios_app_review_gate.py loads the gate by path and reads the history.
    "cmux-next-ios/scripts/app_review_gate.py": frozenset(("release-ios",)),
    "cmux-next-ios/AppStoreReview/rejection-history.json": frozenset(("release-ios",)),
    "cmux-next-ios/AppStoreReview/known-blockers.json": frozenset(("release-ios",)),
    # validate_test_execution_registry.py reads the recipe for the tests it runs.
    "scripts/verify-local.py": frozenset(("preflight", "ci")),
    # test_lint_feature_flags_scope.py reads its parser and registry discovery.
    "scripts/lint-feature-flags.py": frozenset(("preflight", "ci")),
    # test_feature_flag_review_lead_time.py loads the report by path.
    "scripts/report-feature-flag-review-lead-time.py": frozenset(("preflight", "ci")),
    "scripts/verification_receipt.py": frozenset(("ci",)),
    "scripts/ci/app_host_test_products.py": frozenset(("preflight",)),
    "scripts/ci/build_input_fingerprint.py": frozenset(("preflight",)),
    "scripts/ci/build_graph_health.py": frozenset(("preflight",)),
    "scripts/ci/compile-app-host-test-product.sh": frozenset(("preflight",)),
    "scripts/ci/find_admitted_build.py": frozenset(("preflight",)),
    # test_pr_capture_check.py runs the check, which imports the path map.
    "scripts/ci/pr_capture_check.py": frozenset(("ci",)),
    "scripts/cmux-next/media/path_map.py": frozenset(("ci",)),
    # tests/test_ci_pr_media_privacy.py (ci) imports the check, and every
    # upload in tests/test_pr_media.py (preflight) runs it.
    "scripts/ci/pr_media_privacy.py": frozenset(("ci", "preflight")),
    # tests/test_ci_pr_media_privacy.py (ci) runs the publishing action's
    # preflight and Linux OCR tool, reads the action, and OCRs the fixtures.
    "scripts/ci/pr_media_gate.py": frozenset(("ci",)),
    "scripts/ci/pr_media_ocr_tesseract.py": frozenset(("ci",)),
    ".github/actions/pr-media-publish/action.yml": frozenset(("ci",)),
    ".github/actions/pr-media-publish/canary.png": frozenset(("ci",)),
    "tests/fixtures/pr_media_gate/clean.png": frozenset(("ci",)),
    "tests/fixtures/pr_media_gate/seeded-private-term.png": frozenset(("ci",)),
    # test_ci_package_bisect.py loads it by path.
    "scripts/ci/package_bisect.py": frozenset(("ci",)),
    # The local merge-main resolver runs these trusted generators. The
    # resolver also backs the project-file merge driver below.
    "scripts/ci/merge_main_resolver.py": frozenset(("preflight", "ci")),
    "scripts/merge-xcstrings.py": frozenset(("ci",)),
    "scripts/merge-cargo-lock.py": frozenset(("ci",)),  # test_merge_cargo_lock.py
    "scripts/normalize-pbxproj.py": frozenset(("ci",)),
    # test_merge_pbxproj.py runs the merge driver, which runs the normalizer
    # above and borrows union_pbxproj from the local resolver.
    "scripts/merge-pbxproj.py": frozenset(("preflight",)),
    # test_ci_merge_main.py runs merge-main end to end: the green-base
    # selection, the merge resolver above, and the guard runner it reruns
    # failed steps with (test_ci_run_guards.py also imports the runner).
    "scripts/merge-main.sh": frozenset(("ci",)),
    "scripts/ci/merge_main.py": frozenset(("ci",)),
    "scripts/ci/last_green_base.py": frozenset(("ci",)),
    "scripts/ci/run_ci_guards.py": frozenset(("ci",)),
    "scripts/ci/guard_step_inputs.py": frozenset(("ci",)),  # run_ci_guards.py --affected's selection
    "scripts/ci/guards-local.sh": frozenset(("ci",)),

    "scripts/ci/ios_upload_batch_decision.py": frozenset(("release-ios",)),
    "scripts/ci/peer_product_source.py": frozenset(("preflight",)),
    # test_nightly_sign_admit.py runs the admit tool; the shadow test reads
    # the workflow and nightly.yml's producer step. test_ci_workflow_run_sources.py
    # (ci) reads every workflow_run trigger and the tool's job-name match.
    ".github/workflows/nightly-sign.yml": frozenset(("ci", "release-notary")),
    "scripts/ci/nightly_sign_admit.py": frozenset(("ci", "release-notary")),
    "scripts/ci/drop-previous-nightlies-with-other-sparkle-key.sh": frozenset(("release-notary",)),
    "scripts/ci/nightly-sparkle-key.sh": frozenset(("release-notary",)),
    "scripts/cmux-next/embed-cef.sh": frozenset(("ci", "release-notary")),
    "scripts/prepare-release-app-modes.py": frozenset(("ci", "release-notary")),
    "scripts/ci/nightly-steps/embed-provisioning-profile.sh": frozenset(("ci", "release-notary")),
    "scripts/ci/product_input_identity.py": frozenset(("preflight",)),
    "scripts/ci/ci_health_report.py": frozenset(("ci",)),
    "scripts/ci/required_status_checks.py": frozenset(("ci",)),
    "scripts/ci/relocate_package_framework_rpaths.py": frozenset(("preflight",)),
    "scripts/ci/restore-app-host-test-product.sh": frozenset(("preflight",)),
    "scripts/ci/reuse_app_host_products.py": frozenset(("preflight",)),
    "scripts/ci/run_python_test_lane.py": frozenset(("preflight",)),
    "scripts/ci/ci_process_tree.py": frozenset(("app-host-execution", "app-host-watchdog")),
    "scripts/ci/hung_test_watchdog.py": frozenset(("app-host-execution", "app-host-watchdog")),
    "scripts/ci/run_with_timeout.py": frozenset(("app-host-execution", "app-host-watchdog")),
    # test_ci_xcodebuild_noninteractive_helper.py loads it by path.
    "scripts/ci/xcodebuild_noninteractive.py": frozenset(("app-host-watchdog",)),
    # lint-ios-conventions-diff.sh runs lint-ios-package-conventions.sh, which
    # runs the namespace linter, which imports the source mask, against the
    # shrink-only lists. The step is in preflight: test-ios.yml and cmux-next.yml
    # run the same lint for feat-cmux-next, so it is not a release-ios guard.
    "scripts/lint-ios-package-conventions.sh": frozenset(("preflight",)),
    "scripts/lint-ios-package-conventions-baseline.txt": frozenset(("preflight",)),
    "scripts/lint-namespace-types-baseline.txt": frozenset(("preflight",)),
    "scripts/lint-namespace-types-ratchet.txt": frozenset(("preflight",)),
    "scripts/lint_swift_namespaces.py": frozenset(("preflight",)),
    "scripts/swift_source_mask.py": frozenset(("preflight",)),
    # test_ci_reusable_workflow_permissions.py loads it; cmux.ci.guard runs that.
    "scripts/ci/check_reusable_workflow_permissions.py": frozenset(("ci",)),
    "scripts/ci/require_swift_test_execution.py": frozenset(("app-host-execution", "ci")),
    "scripts/ci/package-test-lane/swift_suite_outcomes.py": frozenset(("ci",)),
    "scripts/ci/run-swift-testing-suites.sh": frozenset(("app-host-execution",)),
    # run-swift-testing-suites.sh runs it.
    "scripts/ci/swift_package_submodules.py": frozenset(("app-host-execution",)),
    # run-swift-testing-suites.sh runs it before the build.
    "scripts/ci/swift_suite_names_precheck.py": frozenset(("app-host-execution",)),
    # The swift-package-tests lane; detect_ci_change_areas.py reads its package list.
    "scripts/ci/package-test-lane.sh": frozenset(("app-host-execution", "ci")),
    "scripts/ci/sanitize-xcode-source-packages-cache.py": frozenset(("preflight",)),
    # tests/test_ci_pr_media_lint.py (ci) loads the warn-only lint by path.
    "scripts/ci/pr_media_lint.py": frozenset(("ci",)),
    # detect_ci_change_areas.py imports this to decide the swift-package-tests
    # route, so the ci group's router tests observe an edit to it even though
    # no guard step names it in a `run:`.
    "scripts/ci/select_package_tests.py": frozenset(("ci",)),
    # test_ci_package_interface_fingerprint.py imports it; the package lane runs it.
    "scripts/ci/package_interface_fingerprint.py": frozenset(("ci",)),
    "scripts/ci/swift_incremental_diagnostics.py": frozenset(("preflight",)),
    "scripts/ci/test_execution_registry.py": frozenset(("preflight",)),
    "skills/cmux-cloud-vm/SKILL.md": frozenset(("preflight",)),
    "skills/cmux-cloud-vm/references/agent-workflows.md": frozenset(("preflight",)),
    "skills/cmux-cloud-vm/references/commands.md": frozenset(("preflight",)),
    "skills/cmux-cloud-vm/references/guest.md": frozenset(("preflight",)),
    "tests/test-execution.toml": frozenset(("preflight",)),
}

REGISTRY_FRAGMENT = re.compile(r"tests/test-execution\.d/[^/]+\.toml")

# Changes here can alter which required work runs. They always exercise every
# group, including when the candidate implementation would route more narrowly.
ROUTING_POLICY_PATHS = frozenset({
    ".github/workflows/ci.yml",
    ".github/workflows/ci-guards.yml",
    "scripts/ci/detect_ci_change_areas.py",
    "scripts/ci/ci_source_refs.py",
    "scripts/ci/ci_package_closure.py",
    "scripts/ci/detect_linux_guard_changes.py",
    "scripts/ci/workflow_guard_groups.py",
    "scripts/ci/workload_entrypoints.py",
    "scripts/ci/cmux-workload-profiles.json",
    "tests/test_ci_change_areas.py",
    "tests/fork_runner_routing.py",
    "tests/test_ci_linux_guard_routing.py",
    "tests/test_ci_guard_workflow_structure.py",
})

DETERMINISM_SUFFIXES = (".swift", ".py", ".sh", ".ts", ".tsx", ".js", ".mjs")


def _python_syntax_scan(path: str) -> bool:
    return path.endswith(".py") and path.startswith(("tests/", "tests_v2/", "scripts/"))


def _determinism_scan(path: str) -> bool:
    if not path.endswith(DETERMINISM_SUFFIXES):
        return False
    if path.startswith(("tests/", "tests_v2/", "web/tests/", "webviews/test/")):
        return True
    return path.startswith(("Packages/", "cmux-next-ios/")) and "/Tests/" in path


class GuardWorkflowError(ValueError):
    """ci-guards.yml does not have the shape the step scanner reads."""


def _unquote(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def _indent(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def _job_body(text: str, job_name: str) -> list[str]:
    lines = text.splitlines()
    try:
        start = lines.index(f"  {job_name}:") + 1
    except ValueError as error:
        raise GuardWorkflowError(f"job {job_name} not found") from error
    end = next(
        (index for index in range(start, len(lines))
         if lines[index].strip() and _indent(lines[index]) <= 2
         and not lines[index].lstrip().startswith("#")),
        len(lines),
    )
    return lines[start:end]


def job_names(text: str) -> tuple[str, ...]:
    """Every top-level job in the guard workflow, in file order."""
    _, marker, body = text.partition("\njobs:\n")
    if not marker:
        raise GuardWorkflowError("workflow has no jobs: block")
    names: list[str] = []
    for line in body.splitlines():
        match = JOB_HEADER.fullmatch(line)
        if match is None:
            continue
        if match.group(1) in names:
            raise GuardWorkflowError(f"duplicate job {match.group(1)!r}")
        names.append(match.group(1))
    if not names:
        raise GuardWorkflowError("workflow declares no jobs")
    return tuple(names)


def job_steps(text: str, job_name: str = GUARD_JOB) -> tuple[dict[str, str], ...]:
    """Return the scalar fields of each step in one job.

    The router runs on the runner's bare python3, which has no PyYAML, so this
    reads the job with a small line scanner. The guard tests check that it
    agrees with yaml.safe_load on the real workflow.
    """
    job = _job_body(text, job_name)
    try:
        steps_at = next(index for index, line in enumerate(job) if line.rstrip() == "    steps:")
    except StopIteration as error:
        raise GuardWorkflowError(f"{job_name} has no steps") from error

    steps: list[dict[str, str]] = []
    current: dict[str, str] | None = None
    index = steps_at + 1
    while index < len(job):
        line = job[index]
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            index += 1
            continue
        if line.startswith("      - "):
            current = {}
            steps.append(current)
            line = "        " + line[len("      - "):]
        elif _indent(line) < 8:
            raise GuardWorkflowError(f"unexpected line in {job_name} steps: {line!r}")
        if current is None:
            raise GuardWorkflowError(f"{job_name} step content before the first step")
        index += 1
        if _indent(line) != 8:
            continue  # nested mapping such as `with:` values
        match = re.fullmatch(r"\s*([A-Za-z0-9_-]+):(?:\s+(.*))?", line.rstrip())
        if match is None:
            raise GuardWorkflowError(f"unreadable step line: {line!r}")
        key, value = match.group(1), (match.group(2) or "").strip()
        if value[:1] in {"|", ">"}:
            block: list[str] = []
            while index < len(job) and (not job[index].strip() or _indent(job[index]) > 8):
                block.append(job[index])
                index += 1
            while block and not block[-1].strip():
                block.pop()
            depth = min((_indent(item) for item in block if item.strip()), default=0)
            current[key] = "\n".join(item[depth:] for item in block)
        else:
            current[key] = _unquote(value)
    if not steps:
        raise GuardWorkflowError(f"{job_name} has no steps")
    return tuple(steps)


def guard_steps(text: str) -> tuple[dict[str, str], ...]:
    """The workflow-guard-tests steps."""
    return job_steps(text, GUARD_JOB)


def step_owners(text: str) -> dict[str, str]:
    """Map each group-conditioned step name to its group."""
    owners: dict[str, str] = {}
    for step in guard_steps(text):
        match = GROUP_CONDITION.fullmatch(step.get("if", ""))
        if match is None:
            continue
        name = step.get("name", "")
        if not name or name in owners:
            raise GuardWorkflowError(f"group-conditioned step name missing or repeated: {name!r}")
        owners[name] = match.group(1)
    return owners


def run_paths(run: str) -> list[str]:
    """Paths a `run:` executes, including through a workload profile."""
    paths = DIRECT_PATH.findall(run)
    try:
        profiles = workload_entrypoints.entrypoints(run)
    except (OSError, UnicodeError, ValueError, KeyError) as error:
        raise GuardWorkflowError(f"cannot resolve a workload profile: {error}") from error
    for entrypoint, script in profiles:
        paths.append(entrypoint)
        paths.extend(DIRECT_PATH.findall(script))
    return paths


def direct_path_owners(text: str) -> dict[str, frozenset[str]]:
    """Map each path a group-conditioned step runs directly to its groups."""
    owners: dict[str, set[str]] = {}
    for step in guard_steps(text):
        match = GROUP_CONDITION.fullmatch(step.get("if", ""))
        if match is None:
            continue
        for path in run_paths(step.get("run", "")):
            owners.setdefault(path, set()).add(match.group(1))
    return {path: frozenset(groups) for path, groups in owners.items()}


def job_route(text: str, job_name: str) -> str | None:
    """The workflow input that gates a job, from its own top-level `if:`."""
    for line in _job_body(text, job_name):
        if _indent(line) != 4:
            continue
        key, separator, value = line.strip().partition(":")
        if key == "if" and separator:
            match = ROUTE_CONDITION.fullmatch(_unquote(value))
            return match.group(1) if match else None
        if not separator:
            continue
    return None


def route_direct_paths(text: str) -> dict[str, frozenset[str]]:
    """Map each guard route to the paths its job's steps run directly.

    A guard job names the route that selects it (`if: inputs.<route> ==
    'true'`) and names the tests and scripts it runs. Both halves of "which
    diffs does this guard observe" therefore already live in ci-guards.yml,
    and the router reads them instead of keeping a parallel copy.
    """
    routes: dict[str, set[str]] = {}
    for job_name in job_names(text):
        route = job_route(text, job_name)
        if route is None:
            continue
        paths = routes.setdefault(route, set())
        for step in job_steps(text, job_name):
            paths.update(run_paths(step.get("run", "")))
    if not routes:
        raise GuardWorkflowError("no job is gated on a workflow input")
    return {route: frozenset(paths) for route, paths in routes.items()}


# Product trees no guard step runs directly. A change inside one is observed only by the group a step of which
# names the tree in its own text or in a test or script it runs (a scanner reads the tree, as preflight and release-ios
# read ios/), and by `ci`, the source scanners' group, always. Before this a product path no step named had no owner,
# so groups_for_path answered None and classify_test_groups (the route for pull requests into main) ran every group: on 2026-12-14/15, 64 of 137 pull request heads into main
# ran all 13 groups, and the groups had no red of their own in 3 days.
PRODUCT_TREES = (
    "Sources/", "CLI/", "Resources/", "Packages/", "cmuxTests/", "cmuxCLITests/", "cmuxCLITestSupport/",
    "cmuxUITests/", "cmux.xcodeproj/", "cmux.xcworkspace/", "vendor/bonsplit/", "ios/", "web/", "webviews/",
    "cmux-tui/",
)
ALWAYS_SCANS = "ci"


def _names_tree(text: str, tree: str) -> bool:
    """Whether text names tree as a path (`Sources/x`, `ROOT / "Sources"`, `"ios"`), not inside a longer name."""
    name = re.escape(tree.rstrip("/"))
    return re.search(rf"(?<![A-Za-z0-9_.-]){name}(?![A-Za-z0-9_.-])", text) is not None


@lru_cache(maxsize=1)
def _tree_readers() -> dict[str, frozenset[str]] | None:
    """{product tree: the groups whose steps may read it}, or None when ci-guards.yml cannot be read.

    A step that runs a file this cannot read counts as reading every tree: an unknown reader runs, never skips."""
    root = GUARD_WORKFLOW.parents[2]
    try:
        steps = guard_steps(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, GuardWorkflowError):
        return None
    readers: dict[str, set[str]] = {tree: set() for tree in PRODUCT_TREES}
    for step in steps:
        match = GROUP_CONDITION.fullmatch(step.get("if", ""))
        if match is None:
            continue
        try:
            paths = run_paths(step.get("run", ""))
        except GuardWorkflowError:
            return None
        texts = [step.get("name", ""), step.get("run", "")]
        unreadable = False
        for path in paths:
            try:
                texts.append((root / path).read_text(encoding="utf-8", errors="replace"))
            except (OSError, UnicodeError):
                unreadable = True
        text = "\n".join(texts)
        for tree in PRODUCT_TREES:
            if unreadable or _names_tree(text, tree):
                readers[tree].add(match.group(1))
    return {tree: frozenset(groups) for tree, groups in readers.items()}


@lru_cache(maxsize=1)
def _workflow_path_owners() -> dict[str, frozenset[str]] | None:
    try:
        return direct_path_owners(GUARD_WORKFLOW.read_text(encoding="utf-8"))
    except (OSError, UnicodeError, GuardWorkflowError):
        return None


TEST_MODULE = re.compile(r"tests/([A-Za-z_][A-Za-z0-9_]*)\.py")


@lru_cache(maxsize=4)
def _test_importers(root: Path) -> dict[str, frozenset[str]]:
    """Build the reverse import graph for the test modules under ``root`` once.

    Route classification asks about several shared helpers in one invocation. Scanning every test
    file for each helper made a single route decision take seconds on the full checkout. The graph
    keeps the same line-oriented import matching while making the filesystem walk one-time per root.
    """
    importers: dict[str, set[str]] = {}
    for candidate in sorted((root / "tests").glob("*.py")):
        relative = f"tests/{candidate.name}"
        try:
            text = candidate.read_text(encoding="utf-8")
        except (OSError, UnicodeError):
            continue
        for line in text.splitlines():
            stripped = line.lstrip()
            if stripped.startswith("from "):
                match = re.match(r"from\s+([A-Za-z_][A-Za-z0-9_]*)\s+import\b", stripped)
                if match:
                    importers.setdefault(match.group(1), set()).add(relative)
                continue
            if not stripped.startswith("import "):
                continue
            # The old line-oriented matcher accepted trailing comments, including the
            # ``# noqa`` comments used by most tests. Keep that behavior while indexing
            # comma-separated imports in one pass.
            for item in stripped[7:].split("#", 1)[0].split(","):
                module = item.strip().split(" as ", 1)[0].split(".", 1)[0]
                if re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", module):
                    importers.setdefault(module, set()).add(relative)
    return {module: frozenset(paths) for module, paths in importers.items()}


def _importers(stem: str, root: Path) -> set[str]:
    """tests/*.py files that import the sibling module `stem`, directly or through another
    sibling module (tests/test_x.py imports job_lists_routing, which imports workflow_jobs)."""
    found: set[str] = set()
    pending = [stem]
    graph = _test_importers(root)
    while pending:
        module = pending.pop()
        for relative in graph.get(module, ()):
            if relative in found:
                continue
            found.add(relative)
            pending.append(Path(relative).stem)
    return found


def import_owners(path: str, derived: dict[str, frozenset[str]], root: Path | None = None) -> set[str]:
    """Groups whose guard steps run a test that imports this tests/ module. A shared helper such
    as tests/workflow_jobs.py is never run by a step itself, so without this an edit to it would
    run none of the suites that read it."""
    match = TEST_MODULE.fullmatch(path)
    if match is None:
        return set()
    root = root or GUARD_WORKFLOW.parents[2]
    owners: set[str] = set()
    for importer in _importers(match.group(1), root):
        owners.update(derived.get(importer, ()))
    return owners


def groups_for_path(path: str) -> tuple[str, ...] | None:
    """Return current observers for path, or None when ownership is unknown."""
    if path in ROUTING_POLICY_PATHS:
        return GROUPS

    derived = _workflow_path_owners()
    if derived is None:
        return GROUPS

    owners = set(PATH_OWNERS.get(path, ()))
    if REGISTRY_FRAGMENT.fullmatch(path):
        # A test registry area fragment is read like tests/test-execution.toml was.
        owners.update(PATH_OWNERS["tests/test-execution.toml"])
    owners.update(derived.get(path, ()))
    owners.update(import_owners(path, derived))
    if _python_syntax_scan(path):
        # Syntax compilation is a cheap, deterministic check. Keep it out of
        # the serial preflight bucket, whose other steps install and exercise
        # unrelated tooling such as agent-chat and control-plane generators.
        owners.add("quality-determinism")
    if _determinism_scan(path):
        owners.add("quality-determinism")

    if path == ".github/workflows/ios-testflight.yml":
        owners.update(("preflight", "ci"))
    # The ci group's routing-table check (tests/test_runner_routing_table.py)
    # reads every workflow's runs-on, so it observes every workflow edit. An
    # unowned workflow already runs every group (None below).
    if owners and path.startswith(".github/workflows/") and path.endswith((".yml", ".yaml")):
        owners.add("ci")

    if not owners:
        return None
    return tuple(group for group in GROUPS if group in owners)


def product_tree_groups(path: str) -> tuple[str, ...] | None:
    """The groups a pull request into main runs for a path groups_for_path has no owner for, when it is product source.

    `ci` and the groups that scan the path's tree. None outside PRODUCT_TREES or when ci-guards.yml cannot be read."""
    tree = next((tree for tree in PRODUCT_TREES if path.startswith(tree)), None)
    readers = _tree_readers() if tree else None
    if readers is None:
        return None
    owners = {ALWAYS_SCANS, *readers[tree]}
    return tuple(group for group in GROUPS if group in owners)
