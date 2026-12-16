"""Helpers that read fork and runner routing in .github/workflows (parse_expression and the fork-branch readers).

This was tests/test_ci_fork_runner_routing.py. Leo asked to remove the guard so merge-gating jobs can run on
Blacksmith/Namespace (2026-12-08); its tests are gone and other guards import these readers from here.
"""
# guard-inputs: .github/workflows/
# its walks are `.github/workflows/*.yml` (WORKFLOWS, a local `workflows`).

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

import yaml
# workflow_jobs and job_lists_routing are beside this file: `python3 -I` puts no script folder on sys.path.
sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402
from job_lists_routing import (  # noqa: E402
    NIGHTLY,
    merge_gating_jobs,
    unresolved_name_jobs,
    release_environment_jobs,
    required_checks,
    unresolved_environment_jobs,
    workflow_texts,
)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

FORK_LINUX_BRANCH = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'"
# A fork running CI in its own repository compiles on GitHub-hosted macos-26,
# the image and Xcode main compiles with, so it can hit main's public caches.
FORK_MACOS_BRANCH = "github.repository_owner != 'manaflow-ai' && 'macos-26'"
# Only jobs that need the macOS 15 image itself keep a macos-15 fork branch.
FORK_MACOS_15_BRANCH = "github.repository_owner != 'manaflow-ai' && 'macos-15'"
MACOS_15_FORK_JOBS = {
    # Builds the release Ghostty CLI helper against the macOS 15 SDK.
    ("ci-macos.yml", "swift-package-tests"),
    ("release.yml", "build-ghostty-cli-helper"),
    # Checks the release Ghostty CLI helper's Zig fetch list with a real
    # build, which must use the same macOS 15 SDK as the helper it describes.
    ("cmux-next-source-archive.yml", "archive"),
    # Its matrix exists to cover each macOS major; only the macOS 15 row.
    ("ci-macos-compat.yml", "compat-tests"),
    # Exists to exercise the paste worker on macOS 15.
    ("plain-paste-worker.yml", "macos-15"),
    # Seeds the macOS 15 pool's SwiftPM manifest cache, keyed on its Xcode.
    ("seed-swiftpm-manifests.yml", "seed"),
}
# A matrix job may instead pick a hosted label per row, e.g. to spread
# app-host shards over macos-15 and macos-26. Accepted only when every
# `hosted_runner:` value in the workflow is a GitHub-hosted macOS label.
FORK_MACOS_MATRIX_BRANCH = "github.repository_owner != 'manaflow-ai' && matrix.hosted_runner"
# Windows and ARM64 Linux jobs run on Blacksmith in manaflow-ai; a fork takes
# GitHub's image of the same OS.
FORK_WINDOWS_BRANCH = "github.repository_owner != 'manaflow-ai' && 'windows-2025'"
FORK_LINUX_ARM64_BRANCH = "github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04-arm'"
HOSTED_MACOS_LABELS = {"macos-15", "macos-26"}
# Any Blacksmith runner label. Script names such as
# scripts/blacksmith-bounded-command.sh have no `-Nvcpu-` part.
BLACKSMITH_LABEL = re.compile(r"blacksmith-\d+vcpu-[a-z0-9]+(?:[.-][a-z0-9]+)*")
# A runner identity guard compares runner.name with a Blacksmith scale set's
# VM-name prefix ('<label>-'; VMs are named '<label>-<id>'). It selects no
# runner, so it is not a label a fork could queue on.
BLACKSMITH_RUNNER_NAME_CHECK = re.compile(
    r"startsWith\(runner\.name, '" + BLACKSMITH_LABEL.pattern + r"-'\)"
)
# The CLA jobs' runner identity guard (main's validate-cla-policy.rb is the
# authority): fail unless GitHub-hosted or a Blacksmith VM for an allowlisted
# label, and always fail on an owned glaeda host.
CLA_EPHEMERAL_RUNNER_GUARD_IF = (
    "(runner.environment != 'github-hosted'"
    " && !startsWith(runner.name, 'blacksmith-2vcpu-ubuntu-2404-')"
    " && !startsWith(runner.name, 'blacksmith-4vcpu-ubuntu-2404-'))"
    " || contains(runner.name, 'glaeda')"
)
FORK_BRANCHES = (
    FORK_LINUX_BRANCH,
    FORK_MACOS_BRANCH,
    FORK_MACOS_15_BRANCH,
    FORK_MACOS_MATRIX_BRANCH,
    FORK_WINDOWS_BRANCH,
    FORK_LINUX_ARM64_BRANCH,
)
OWNER_ONLY_JOB_IF = "if: github.repository_owner == 'manaflow-ai'"
EXPRESSION = gh_expressions.EXPRESSION
JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$")
INPUT_HEADER = re.compile(r"^      ([A-Za-z0-9_-]+):\s*$")
# (workflow, stripped line) -> why a Blacksmith label there may stay ungated.
UNGATED_BLACKSMITH_ALLOWED = {
    ("reload-build.yml", "macOS runner label to build on. Blacksmith (blacksmith-6vcpu-macos-26),"): (
        "description text of the runner input, not a value"
    ),
    ("ci-health-report.yml", "MACOS_RUNNER_BACKGROUND=${{ vars.MACOS_RUNNER_BACKGROUND || 'blacksmith-6vcpu-macos-15' }}"): (
        "report text that prints the lane's effective label, not a runs-on value"
    ),
    ("cmux-next-fast-tier-seed.yml",
     '[{"pool": "blacksmith", "runner": "blacksmith-6vcpu-macos-26", "workspace": "/Users/runner/_work/cmux/cmux", "timeout": 50},'): (
        "a seed pool row in the `due` job, which runs only when github.repository == 'manaflow-ai/cmux' "
        "(stricter than the owner check); the seed job reading it has the same gate"
    ),
    ("cmux-next-fast-tier-seed.yml",
     '{"pool": "blacksmith-root2", "runner": "blacksmith-6vcpu-macos-26", "workspace": "/Users/runner/_work/cmux-2/cmux", "timeout": 50},'): (
        "the second seed root's pool row in the same `due` job (github.repository == 'manaflow-ai/cmux'); "
        "the seed job reading it has the same gate"
    ),
    ("cmux-next-fast-tier-seed.yml",
     '{"pool": "blacksmith-root3", "runner": "blacksmith-6vcpu-macos-26", "workspace": "/Users/runner/_work/cmux-3/cmux", "timeout": 50}]'): (
        "the third seed root's pool row in the same `due` job (github.repository == 'manaflow-ai/cmux'); "
        "the seed job reading it has the same gate"
    ),
}
# Release publication controls are trusted release-environment jobs. They must
# stay on the trusted Blacksmith fallback for forks too; a hosted runner cannot
# receive release credentials.
RELEASE_PUBLICATION_JOBS = {
    "publish-nightly", "publish-nightly-next-github",
}
# Which release job may keep that fallback is a choice, so the set stays hand-kept, but
# every nightly.yml job that can run under a release environment must be classified:
# exempt above, or here with why it keeps the owner fork branch like any other job.
# test_every_release_environment_job_is_classified fails on a new one.
RELEASE_JOBS_FORK_GATED = {
    "nightly-next-deltas": "builds and publishes post-feed deltas on the nightly build route; starts with the owner fork branch",
    "retry-nightly-next": "re-dispatches nightly-next under release-next (cmux#81571); its runs-on starts with the owner fork branch",
    "build-sign-notarize-nightly": "signs and notarizes on the nightly mini; its runs-on starts with the owner fork branch",
    "recover-nightly-next-notarization": "finishes a pending notarization on the nightly mini; starts with the owner fork branch",
    "keep-published-dsyms": "uploads dSYMs after publication; starts with the owner fork branch",
    "generate-nightly-deltas": "signs Sparkle deltas on the nightly build route; starts with the owner fork branch",
    "republish-nightly-deltas": "re-uploads deltas from the nightly build route; starts with the owner fork branch",
    "publish-release-notes": "publishes release notes; runs on GitHub-hosted ubuntu-24.04 behind the owner fork branch",
    "nightly-next-one": "builds, signs and notarizes nightly-next on the signing Mac; starts with the owner fork branch",
    "nightly-next-one-publish": "publishes the build nightly-next-one signed (RFD 0217) from the need-secret pool; its "
    "runs-on starts with the owner fork branch (ubuntu-24.04 on forks)",
    "sign-live-code-variant": "signs, notarizes and publishes the live code variant on the signing Mac; starts with the owner fork branch",
    "upload-live-code-modules": "uploads the live code module outputs to R2 with the feed keys (#82119); runs on "
    "cmux-need-secret-nightly behind the owner fork branch (ubuntu-24.04 off manaflow-ai)",
    "publish-live-code-variant": "publishes the notarized live code variant to R2 with the feed keys (#82119); runs on "
    "cmux-need-secret-nightly behind the owner fork branch (ubuntu-24.04 off manaflow-ai)",
    "restore-historical-notes": "restores nightly-next release notes under the publish lease; runs only on manaflow-ai/cmux (an owner-only job), on the nightly JIT runner",
    "nightly-next-pkg": "builds, signs, notarizes and uploads the pre-warming .pkg on the signing Mac; starts with the owner fork branch",
    "nightly-next-variant-from-r2": "reads the tested DMG back from R2 and uploads the variant artifact; ubuntu-24.04 behind the owner fork branch",
    "shadow-release-publisher": "writes the shadow appcast and comparison rows under R2's nightly-next/shadow/ (no app reads "
    "them, #75046); runs only on manaflow-ai/cmux's nightly-next ref (an owner-only job), on cmux-linux",
    "admit-nightly-next-source": "reserves the resolved build source in R2 under release-next (cmux#76932); runs only "
    "on manaflow-ai/cmux's nightly-next ref (an owner-only job), on the nightly JIT runner",
    "release-unadopted-nightly-next-source": "releases the R2 source reservation a signer did not adopt; needs "
    "admit-nightly-next-source's attempt, so it runs only where that owner-only job ran, on the nightly JIT runner",
    "admit-manual-nightly-next-source": "reserves a manual publish's build source in R2 under release-next (#77825); "
    "runs only when decide's manual_source_admission is true, which needs manaflow-ai/cmux's nightly-next ref (an "
    "owner-only job), on the nightly JIT runner behind the owner fork branch",
    "release-manual-nightly-next-source": "releases that manual R2 reservation after split publication; needs "
    "admit-manual-nightly-next-source's attempt, so it runs only where that job ran, on the nightly JIT runner",
}


def unclassified_release_jobs(jobs: dict) -> set[str]:
    """Release-environment jobs neither exempt nor named as fork-gated. A job whose environment
    cannot be resolved counts too: it may be a release job."""
    candidates = release_environment_jobs(jobs) | unresolved_environment_jobs(jobs)
    return candidates - RELEASE_PUBLICATION_JOBS - set(RELEASE_JOBS_FORK_GATED)


def stale_release_classifications(jobs: dict) -> set[str]:
    """Classified names that are not release-environment jobs (renamed, removed or moved)."""
    return (RELEASE_PUBLICATION_JOBS | set(RELEASE_JOBS_FORK_GATED)) - release_environment_jobs(jobs)
# (workflow, dispatch input) -> why its Blacksmith default and choices may be
# read before the fork branch.
UNTRANSLATED_DISPATCH_INPUTS: dict[tuple[str, str], str] = {}
LOCAL_WORKFLOW_CALL = re.compile(
    r"uses:\s+\./\.github/workflows/([A-Za-z0-9_.-]+\.ya?ml)"
)
# Events an outside contributor can start in manaflow-ai's own context, with
# its secrets and, for pull_request_target, a write token. A comment event
# does not say whether its pull request comes from a fork, so the fork branch
# below cannot gate these: their jobs pin a GitHub-hosted label.
# Matched as a whole word anywhere in the `on:` value, so block, inline,
# list and mapping forms all count.
OUTSIDER_TRIGGER = re.compile(
    r"(?<![\w-])(?:pull_request_target|issue_comment|issues|pull_request_review"
    r"|pull_request_review_comment|discussion|discussion_comment)(?![\w-])"
)
# A job holding this in its `if` never starts for a fork pull_request_target run.
SAME_REPOSITORY_GATE = (
    "github.event_name != 'pull_request_target' || "
    "github.event.pull_request.head.repo.full_name == github.repository"
)
# A workflow_run job holding this never acts on a run a fork head started.
WORKFLOW_RUN_GATE = "github.event.workflow_run.head_repository.full_name == github.repository"
HOSTED_LITERAL_RUNNER = re.compile(
    r"^\s*runs-on:\s*(?:ubuntu-\d+\.\d+|ubuntu-latest|macos-\d+)\s*(?:#.*)?$"
)
# The one runner selector a trusted-token job may use. CI_TRUSTED_RUNNER can
# only choose among ephemeral labels listed here, in the base-branch workflow:
# a Blacksmith VM that runs one job and is destroyed. Any other value,
# including a persistent mini's label or GitHub-hosted Ubuntu (the hosted pool
# started nothing for hours on 2026-11-18), falls back to Blacksmith, and a
# fork running its own CI gets GitHub-hosted.
TRUSTED_RUNNER_LABELS = ("blacksmith-2vcpu-ubuntu-2404", "blacksmith-4vcpu-ubuntu-2404")
TRUSTED_RUNNER_EXPRESSION = (
    "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || contains(fromJSON('"
    + json.dumps(list(TRUSTED_RUNNER_LABELS), separators=(",", ":"))
    + "'), vars.CI_TRUSTED_RUNNER) && vars.CI_TRUSTED_RUNNER || 'blacksmith-4vcpu-ubuntu-2404' }}"
)
# The pull-request and issue bots hold write tokens and may be started by an outsider's event, so they lead with the
# PR control label (cmux-need-gate-control: one-job JIT VMs, deleted after the job, no persistent runner
# registers it) after the fork branch, behind their own switch; the repair workflows lead with the repair label the
# same way (main's copies, tests/test_ci_write_token_jit_label.py). Either operand turns off with its variable and
# leaves the trusted selector after it unchanged, so it can only ever add that one literal label.
PR_CONTROL_FIRST_OPERAND = "vars.CI_PR_CONTROL_SKIP_FLEET != '1' && 'cmux-need-gate-control' || "
REPAIR_FIRST_OPERAND = "vars.CI_REPAIR_SKIP_FLEET != '1' && 'cmux-need-secret-repair' || "
# The required merge gates (backend-migrations.yml) run on the reserved gate label alone, a literal no variable moves:
# one-job GCP JIT VMs, deleted after the job. #70102 dropped its CI_GATE_SKIP_FLEET switch and the fallback after it
# (goal linux-pickers-gone: no variable picks a Linux runner; #68244 had already retired that fallback's Blacksmith label).
GATE_LABEL = "cmux-need-gate"
TRUSTED_GATE_EXPRESSION = f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || '{GATE_LABEL}' }}}}"
# The selector frozen to the label it resolved to (scripts/ci/one_linux_label.py freeze_line, 2026-11-24: CI_TRUSTED_RUNNER
# held blacksmith-4vcpu-ubuntu-2404 and both skip switches '1'): one listed ephemeral label as a literal, which no
# variable can move.
TRUSTED_RUNNER_FROZEN = tuple(
    f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || '{label}' }}}}" for label in TRUSTED_RUNNER_LABELS)
TRUSTED_RUNNER_EXPRESSIONS = (TRUSTED_RUNNER_EXPRESSION, *TRUSTED_RUNNER_FROZEN, *(
    TRUSTED_RUNNER_EXPRESSION.replace("'ubuntu-24.04' || ", "'ubuntu-24.04' || " + operand, 1)
    for operand in (PR_CONTROL_FIRST_OPERAND, REPAIR_FIRST_OPERAND)), TRUSTED_GATE_EXPRESSION)
TRUSTED_RUNNER_LINE = re.compile(
    r"^\s*runs-on:\s*(?:" + "|".join(map(re.escape, TRUSTED_RUNNER_EXPRESSIONS)) + r")\s*(?:#.*)?$")
# The one named exception: language-boundaries.yml keeps the selector that still admits ubuntu-24.04, because its
# own guard refuses a change to it without Leo's leo-approved-port label; a follow-up PR carries it. Only that file.
LEGACY_TRUSTED_RUNNER_EXPRESSION = TRUSTED_RUNNER_EXPRESSION.replace("('[", "('[\"ubuntu-24.04\",", 1)
LEGACY_TRUSTED_RUNNER_WORKFLOWS = frozenset({"language-boundaries.yml"})
LEGACY_TRUSTED_RUNNER_LINE = re.compile(
    r"^\s*runs-on:\s*" + re.escape(LEGACY_TRUSTED_RUNNER_EXPRESSION) + r"\s*(?:#.*)?$")


def trusted_runner_line(workflow: str, line: str) -> bool:
    return bool(TRUSTED_RUNNER_LINE.match(line) or (
        workflow in LEGACY_TRUSTED_RUNNER_WORKFLOWS and LEGACY_TRUSTED_RUNNER_LINE.match(line)))


# An outsider-started job holding a token or key may also name one one-job GCP JIT label as a literal right after the
# fork branch (tests/test_ci_write_token_jit_label.py; #67653 wrote the switch out): a VM made for that one job and
# deleted after it, which no persistent runner carries and no variable moves. Outsider-triggered jobs only; a
# merge-gating job still takes trusted_runner_line.
OUTSIDER_JIT_LABELS = ("cmux-need-secret", "cmux-need-gate-control")
OUTSIDER_JIT_LINE = re.compile(r"^\s*runs-on:\s*(?:" + "|".join(
    re.escape(f"${{{{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || '{label}' }}}}")
    for label in OUTSIDER_JIT_LABELS) + r")\s*(?:#.*)?$")


# Merge-gating checks: a ruleset requires them, so they must not depend on one runner provider.
# Derived, not hand-kept: every job that reports a context in REQUIRED_CHECKS
# (scripts/ci/required_status_checks.py, kept honest by required-checks-drift.yml), plus the
# jobs it needs.
# (workflow, job) -> why a merge-gating job takes another route.
TRUSTED_RUNNER_EXEMPT = {
}
# (workflow, job) -> why a job whose name could report a required context only through a part nothing resolves
# (job_lists_routing.unresolved_name_jobs) is not one. Any other such job counts as merge-gating, so it must take
# the trusted route; an entry whose name now resolves, or that could no longer match, is stale.
UNRESOLVED_NAME_EXEMPT = {
    ("ci-compile-attribution.yml", "report"): (
        "workflow_run/workflow_dispatch report job named by the analysis headline of a finished run; it reports "
        "on that run's commit after the fact, never a pull request's required context"
    ),
    ("rust-workspaces.yml", "workspace"): (
        "named by matrix.root, a Cargo workspace directory from the plan job (its working-directory and cache "
        "key), never one of the required context names"
    ),
}
# (workflow, job) names the feat-only jobs below, which main has no copy of.
UNRESOLVED_NAME_EXEMPT.update({
    ("cmux-next-degenerate-lab.yml", "run"): (
        "named by matrix.name, a lab part from the plan job, never one of the required context names; the lab "
        "is an advisory nightly/smoke lab on the owned cmux-linux pool"
    ),
    ("cmux-machine-channel.yml", "build-x86_64"): (
        "named 'build-machine-channel [ARCH lane N]', never one of the required context names; builds on the owned "
        "cmux-linux pool"
    ),
    ("cmux-machine-channel.yml", "build-aarch64"): (
        "named 'build-machine-channel [ARCH lane N]', never one of the required context names; builds on the owned "
        "cmux-linux pool"
    ),
})
# (workflow, job) -> why a job outside the required contexts still takes the trusted route.
TRUSTED_RUNNER_EXTRA_JOBS: dict[tuple[str, str], str] = {}
# Parser-regression anchors: a derivation that loses these has stopped reading the workflows.
TRUSTED_RUNNER_ANCHORS = {("backend-migrations.yml", "gate")}


def trusted_runner_jobs(texts: dict[str, str]) -> set[tuple[str, str]]:
    return ((merge_gating_jobs(texts, required_checks(), UNRESOLVED_NAME_EXEMPT) - set(TRUSTED_RUNNER_EXEMPT))
            | set(TRUSTED_RUNNER_EXTRA_JOBS))


def trusted_runner_route_errors(texts: dict[str, str]) -> dict[tuple[str, str], str]:
    """Each merge-gating job whose runs-on is not exactly the trusted selector, with the reason."""
    errors: dict[tuple[str, str], str] = {}
    for workflow, job in sorted(trusted_runner_jobs(texts)):
        text = texts.get(workflow)
        body = workflow_jobs.jobs(text).get(job) if text else None
        if body is None:
            errors[(workflow, job)] = f"{workflow} has no job {job}"
            continue
        runs_on = workflow_jobs.runs_on(body)
        if not trusted_runner_line(workflow, f"runs-on: {runs_on}"):
            errors[(workflow, job)] = f"runs-on is not the trusted selector: {runs_on}"
    return errors



# A fork pull request into manaflow-ai runs with repository_owner ==
# 'manaflow-ai', so the owner branches above do not catch it. Before any
# repository variable or pool picker output can pick a runner, it must take
# this branch to a Blacksmith or GitHub-hosted label, because the runner
# variables, and any pool pr_runner_pool.py may learn later, may name owned
# self-hosted machines. The branch either names a label or keeps the picker's
# choice only when it is a Blacksmith label (the picker already limits forks
# to ephemeral pools; this restates that where the runner is picked).
# Comparing full_name instead of reading head.repo.fork also covers a deleted
# head repository (head.repo is null).
FORK_PULL_REQUEST_CONDITIONS = frozenset(
    {
        ("==", "github.event_name", "'pull_request'"),
        ("!=", "github.event.pull_request.head.repo.full_name", "github.repository"),
    }
)
# `github.event_name == 'pull_request' && '<label>'` alone also works: it
# sends every pull request, fork or not, to the label.
PULL_REQUEST_CONDITION = ("==", "github.event_name", "'pull_request'")
FORK_PULL_REQUEST_LABEL = re.compile(
    # Blacksmith's ARM Linux labels end in -arm (blacksmith-4vcpu-ubuntu-2404-arm): a Blacksmith VM like the rest.
    r"blacksmith-\d+vcpu-(?:macos|ubuntu|windows)-[a-z0-9.]+(?:-arm)?|macos-\d+|ubuntu-[a-z0-9.-]+|windows-\d+"
)
# Values that can resolve to an owned self-hosted label. A variable counts on
# any line (env mirrors such as CMUX_PRODUCT_RUNNER must agree with runs-on); a
# matrix pool or the pull request pool picker's output only where it picks the
# runner.
#
# LINUX_RUNNER and LINUX_ARM64_RUNNER name Blacksmith and GitHub-hosted labels
# today, but they are free-form like MACOS_RUNNER_*, and
# docs/ci-runner-capability-labels.md maps them to self-hosted `linux` labels.
# Nothing keeps them hosted except their current values, so they are gated too.
# Context names are case-insensitive, and `vars['X']` reads the same value as
# `vars.X`; _refs normalizes the index form before matching.
# CI_SIDE_LANE_RUNNER and CI_LIGHT_LANE_RUNNER name owned side labels outright
# (runner_label_policy.side_lane_reason), and CI_AWS_SIDE_RUNNER the owned AWS
# pool (aws_side_reason), so every read of them is gated too. CI_FAST_LANE_RUNNER
# names the fast tier's own owned label and CI_SESSION_LANE_RUNNER generated
# files' session label, so they are gated as well.
OWNED_RUNNER_NAME = r"(?:MACOS_RUNNER_\w+|LINUX_RUNNER|LINUX_ARM64_RUNNER|CI_SIDE_LANE_RUNNER|CI_SIDE_LANE_LABELS|CI_LIGHT_LANE_RUNNER|CI_AWS_SIDE_RUNNER|CI_FAST_LANE_RUNNER|CI_SESSION_LANE_RUNNER)"
OWNED_RUNNER_VARIABLE = re.compile(
    rf"\bvars(?:\.{OWNED_RUNNER_NAME}\b|\[\s*'{OWNED_RUNNER_NAME}'\s*\])", re.IGNORECASE
)
OWNED_RUNNER_SELECTOR = re.compile(
    OWNED_RUNNER_VARIABLE.pattern
    + r"|\bmatrix(?:\.pr_runner\b|\[\s*'pr_runner'\s*\])"
    + r"|\binputs(?:\.pr_runner\b|\[\s*'pr_runner'\s*\])"
    + r"|\bneeds\.changes\.outputs\.macos_pr_runner\b",
    re.IGNORECASE,
)
# (workflow, stripped line) -> why a runner variable read there picks no runner.
FORK_GATE_EXEMPT = {
    ("cmux-tui-windows-check.yml", "runs-on: ${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || !startsWith(vars.LINUX_RUNNER, 'blacksmith-') && vars.LINUX_RUNNER || vars.CI_CLOUD_OVERFLOW_SAVED && fromJSON(vars.RUNNER_POOLS).linux_16 || fromJSON(vars.RUNNER_POOLS).linux_8 }}"): (
        "windows-gnu-check's job if skips a fork pull request head (head.repo.full_name == "
        "github.repository), so fork code never reaches this selector"
    ),
    ("cmux-next.yml", "FAST_LABEL: ${{ vars.CI_FAST_LANE_RUNNER }}"): (
        "side_lane_placement.py's input: the placement step is gated to glaeda routes "
        "(never a fork) and selects no runner; fast_route() writes it to fast_runner "
        "only while one of its runners is idle"
    ),
    ("ci.yml", "DEFAULT_RUNNER: ${{ vars.MACOS_RUNNER_PR }}"): (
        "pr_runner_pool.py's input: it compares the lane with its default and "
        "ignores it for a fork head, and every runs-on reading its output takes "
        "the fork branch first"
    ),
    ("ci.yml", "MACOS_RUNNER_PR: ${{ vars.MACOS_RUNNER_PR }}"): (
        "pr_runner_pool.py's input: it ignores the default for an untrusted fork head, "
        "and every runs-on reading its output gates the selected label"
    ),
    ("test-ios.yml", "RUNNER_VARIABLE: ${{ vars.MACOS_RUNNER_TESTS || vars.MACOS_RUNNER_IOS }}"): (
        "ios_runner_pool.py's input: for a fork head (--fork) the picker returns "
        "its hosted 6vcpu pool without reading this default, and every runs-on "
        "reads its output"
    ),
}


class ExpressionSyntaxError(ValueError):
    pass


_TOKEN = re.compile(
    r"""
    \s*(?:
      (?P<string>'(?:[^']|'')*')
    | (?P<number>-?\d+(?:\.\d+)?)
    | (?P<op>&&|\|\||==|!=|<=|>=|[!<>()\[\],.*])
    | (?P<name>[A-Za-z_][A-Za-z0-9_-]*)
    )
    """,
    re.VERBOSE,
)


def _tokenize(source: str) -> list[tuple[str, str]]:
    tokens: list[tuple[str, str]] = []
    position = 0
    source = source.rstrip()
    while position < len(source):
        match = _TOKEN.match(source, position)
        if not match or match.end() == position:
            raise ExpressionSyntaxError(f"unexpected {source[position:]!r}")
        kind = match.lastgroup
        assert kind is not None
        tokens.append((kind, match.group(kind)))
        position = match.end()
    return tokens


class _Parser:
    """Recursive-descent parser for GitHub Actions `${{ }}` expressions.

    Nodes are tuples:
      ("or", [node, ...]) and ("and", [node, ...]), flattened;
      ("not", node); ("cmp", op, left, right);
      ("literal", source text); ("ref", "a.b['c'].*"); ("call", name, [args]).
    A parenthesized `||` chain inside a `||` chain flattens into it, because
    `a || (b || c)` evaluates exactly like `a || b || c`.
    """

    def __init__(self, source: str) -> None:
        self.tokens = _tokenize(source)
        self.index = 0

    def parse(self) -> tuple:
        node = self._or()
        if self.index != len(self.tokens):
            raise ExpressionSyntaxError(f"trailing {self.tokens[self.index][1]!r}")
        return node

    def _peek(self) -> str | None:
        return self.tokens[self.index][1] if self.index < len(self.tokens) else None

    def _take(self, expected: str | None = None) -> tuple[str, str]:
        if self.index >= len(self.tokens):
            raise ExpressionSyntaxError("unexpected end of expression")
        token = self.tokens[self.index]
        if expected is not None and token[1] != expected:
            raise ExpressionSyntaxError(f"expected {expected!r}, got {token[1]!r}")
        self.index += 1
        return token

    def _chain(self, operator: str, operand) -> tuple:
        items = [operand()]
        while self._peek() == operator:
            self._take()
            items.append(operand())
        if len(items) == 1:
            return items[0]
        kind = "or" if operator == "||" else "and"
        flat: list[tuple] = []
        for item in items:
            flat.extend(item[1] if item[0] == kind else [item])
        return (kind, flat)

    def _or(self) -> tuple:
        return self._chain("||", self._and)

    def _and(self) -> tuple:
        return self._chain("&&", self._comparison)

    def _comparison(self) -> tuple:
        left = self._unary()
        while self._peek() in ("==", "!=", "<", "<=", ">", ">="):
            operator = self._take()[1]
            left = ("cmp", operator, left, self._unary())
        return left

    def _unary(self) -> tuple:
        if self._peek() == "!":
            self._take()
            return ("not", self._unary())
        return self._primary()

    def _primary(self) -> tuple:
        kind, text = self._take()
        if text == "(":
            node = self._or()
            self._take(")")
            return node
        if kind in ("string", "number") or (kind == "name" and text in ("true", "false", "null")):
            return ("literal", text)
        if kind != "name":
            raise ExpressionSyntaxError(f"unexpected {text!r}")
        if self._peek() == "(":
            self._take()
            args: list[tuple] = []
            if self._peek() != ")":
                args.append(self._or())
                while self._peek() == ",":
                    self._take()
                    args.append(self._or())
            self._take(")")
            call = ("call", text, args)
            # Keep the declared pool member selected by a RUNNER_POOLS
            # property so expression test evaluators can resolve it from the
            # repository's pool declaration. Preserve the historical AST for
            # other fromJSON() property/index expressions.
            if (text.lower() == "fromjson" and len(args) == 1 and args[0] == ("ref", "vars.RUNNER_POOLS")
                    and self._peek() == "."):
                self._take(".")
                property_token = self._take()
                if property_token[0] != "name":
                    raise ExpressionSyntaxError(f"bad pool property {property_token[1]!r}")
                return ("pool", property_token[1])
            if self._peek() not in (".", "["):
                return call
            # e.g. fromJSON(x)[0]: an index into a call's result. Its refs are
            # the call's, so keep the call and drop the index.
            self._path("")
            return call
        return ("ref", self._path(text))

    def _path(self, path: str) -> str:
        while self._peek() in (".", "["):
            if self._take()[1] == ".":
                part = self._take()
                if part[0] != "name" and part[1] != "*":
                    raise ExpressionSyntaxError(f"bad property {part[1]!r}")
                path += "." + part[1]
            else:
                inner = self._take()
                if inner[0] not in ("string", "number") and inner[1] != "*":
                    raise ExpressionSyntaxError(f"bad index {inner[1]!r}")
                self._take("]")
                path += f"[{inner[1]}]"
        return path


def parse_expression(source: str) -> tuple:
    return _Parser(source).parse()


def evaluate_runner_condition(node: tuple, context: dict[str, str]) -> bool | str:
    """Evaluate a runner-identity condition whose refs are strings.

    Covers the subset the CLA runner guard uses. As in GitHub Actions,
    comparisons, startsWith and contains ignore case.
    """
    kind = node[0]
    if kind == "or":
        return any(evaluate_runner_condition(child, context) for child in node[1])
    if kind == "and":
        return all(evaluate_runner_condition(child, context) for child in node[1])
    if kind == "not":
        return not evaluate_runner_condition(node[1], context)
    if kind == "literal" and node[1].startswith("'"):
        return node[1][1:-1].replace("''", "'")
    if kind == "ref":
        return context[node[1]]
    if kind == "cmp" and node[1] in ("==", "!="):
        left = str(evaluate_runner_condition(node[2], context)).lower()
        right = str(evaluate_runner_condition(node[3], context)).lower()
        return (left == right) == (node[1] == "==")
    if kind == "call" and node[1] in ("startsWith", "contains") and len(node[2]) == 2:
        haystack, needle = (str(evaluate_runner_condition(arg, context)).lower() for arg in node[2])
        return haystack.startswith(needle) if node[1] == "startsWith" else needle in haystack
    raise ExpressionSyntaxError(f"unsupported runner condition {node!r}")


def _refs(node: tuple) -> list[str]:
    kind = node[0]
    if kind == "ref":
        return [re.sub(r"\['([A-Za-z_][A-Za-z0-9_-]*)'\]", r".\1", node[1])]
    if kind in ("or", "and"):
        return [ref for child in node[1] for ref in _refs(child)]
    if kind == "not":
        return _refs(node[1])
    if kind == "cmp":
        return _refs(node[2]) + _refs(node[3])
    if kind == "call":
        return [ref for arg in node[2] for ref in _refs(arg)]
    return []


def _owned(node: tuple, selector: re.Pattern[str]) -> list[str]:
    return [ref for ref in _refs(node) if selector.fullmatch(ref)]


def _condition_key(node: tuple) -> tuple[str, str, str] | None:
    if node[0] != "cmp" or node[2][0] not in ("ref", "literal") or node[3][0] not in ("ref", "literal"):
        return None
    return (node[1], node[2][1], node[3][1])


def _guarded_literal(node: tuple) -> tuple[list[tuple], str] | None:
    """(conditions, label) for `cond && ... && 'label'`, else None."""
    if node[0] != "and" or node[1][-1][0] != "literal" or not node[1][-1][1].startswith("'"):
        return None
    return node[1][:-1], node[1][-1][1][1:-1]


def _blacksmith_pick(node: tuple) -> bool:
    """`startsWith(X, 'blacksmith-') && X || 'blacksmith-...'`: keep a picked
    runner only when it is a Blacksmith label, else fall back to one."""
    if node[0] != "or" or len(node[1]) != 2:
        return False
    kept, fallback = node[1]
    if fallback[0] == "pool":
        fallback_ok = True
    else:
        fallback_ok = fallback[0] == "literal" and bool(
            re.fullmatch(r"'blacksmith-\d+vcpu-macos-\d+'", fallback[1])
        )
    if not fallback_ok:
        return False
    if kept[0] != "and" or len(kept[1]) != 2:
        return False
    check, picked = kept[1]
    return (
        picked[0] == "ref"
        and check == ("call", "startsWith", [picked, ("literal", "'blacksmith-'")])
    )


def _trusted_fork_exclusion(node: tuple) -> bool:
    # The trusted allowlist is the one intentional exception to the hosted
    # fork branch. Every other fork must take the Blacksmith branch first.
    return (
        node[0] == "not"
        and node[1][0] == "call"
        and node[1][1] == "contains"
        and len(node[1][2]) == 2
        and node[1][2][0][0] == "call"
        and node[1][2][0][1] == "fromJSON"
        and _refs(node[1][2][0][2][0])
        and _refs(node[1][2][0][2][0])[0].endswith("owned_head_repos")
        and _refs(node[1][2][1]) == ["github.event.pull_request.head.repo.full_name"]
    )


def _is_fork_pull_request_branch(node: tuple) -> bool:
    if node[0] == "and" and node[1] and node[1][-1][0] == "pool":
        conditions = node[1][:-1]
        keys = [_condition_key(condition) for condition in conditions]
        if None not in keys and set(keys) == FORK_PULL_REQUEST_CONDITIONS:
            return True
        if (len(conditions) == 3 and None not in keys[:2]
                and set(keys[:2]) == FORK_PULL_REQUEST_CONDITIONS
                and _trusted_fork_exclusion(conditions[2])):
            return True
        return False
    if node[0] == "and" and node[1] and _blacksmith_pick(node[1][-1]):
        conditions = node[1][:-1]
        keys = [_condition_key(condition) for condition in conditions]
        if None not in keys and set(keys) == FORK_PULL_REQUEST_CONDITIONS:
            return True
        return (
            None not in keys[:2]
            and set(keys[:2]) == FORK_PULL_REQUEST_CONDITIONS
            and len(conditions) == 3
            and _trusted_fork_exclusion(conditions[2])
        )
    guarded = _guarded_literal(node)
    if not guarded:
        return False
    conditions, label = guarded
    keys = [_condition_key(condition) for condition in conditions]
    if None not in keys and set(keys) == FORK_PULL_REQUEST_CONDITIONS:
        return bool(FORK_PULL_REQUEST_LABEL.fullmatch(label))
    if (
        len(conditions) == 3
        and None not in keys[:2]
        and set(keys[:2]) == FORK_PULL_REQUEST_CONDITIONS
        and _trusted_fork_exclusion(conditions[2])
    ):
        return bool(FORK_PULL_REQUEST_LABEL.fullmatch(label))
    if None in keys or keys != [PULL_REQUEST_CONDITION]:
        return False
    return bool(FORK_PULL_REQUEST_LABEL.fullmatch(label))


def _ends_in_pool(node: tuple) -> bool:
    """Whether a disjunct's selected value is a declared Blacksmith pool."""
    if node[0] == "pool":
        return True
    if node[0] == "and" and node[1]:
        return _ends_in_pool(node[1][-1])
    if node[0] == "or" and node[1]:
        return all(_ends_in_pool(child) for child in node[1])
    return False


def _forks_first_inside(node: tuple) -> bool:
    """Whether a guarded disjunct picks its value with the fork branch first.

    e.g. ``verdict == 'pass' && (FORK && 'blacksmith-2vcpu-ubuntu-2404' ||
    'cmux-linux')``: a fork pull request takes the Blacksmith literal inside
    the parentheses, so the owned label after it is same-repository only.
    """
    if node[0] != "and" or not node[1]:
        return False
    tail = node[1][-1]
    return tail[0] == "or" and bool(tail[1]) and _is_fork_pull_request_branch(tail[1][0])


def _runner_value_error(
    node: tuple, selector: re.Pattern[str], dispatch_inputs_are_empty: bool
) -> str | None:
    """Why a runner-valued expression lets a fork PR read an owned selector."""
    owned = _owned(node, selector)
    if not owned:
        return None
    if node[0] == "call":
        # e.g. startsWith(<runner expression>, 'tart-'): each argument that
        # reads a selector is a runner expression of its own.
        for arg in node[2]:
            error = _runner_value_error(arg, selector, dispatch_inputs_are_empty)
            if error:
                return error
        return None
    disjuncts = node[1] if node[0] == "or" else [node]
    for disjunct in disjuncts:
        if _is_fork_pull_request_branch(disjunct):
            return None
        if _ends_in_pool(disjunct) or _forks_first_inside(disjunct):
            continue
        early = _owned(disjunct, selector)
        if early:
            return f"checks {early[0]} before the fork pull-request branch"
        # Anything else ahead of the fork branch must be a condition that picks
        # a literal label, such as the owner branch. A bare dispatch input is
        # empty on a pull_request run, but only if no caller can pass it.
        guarded = _guarded_literal(disjunct)
        if guarded and FORK_PULL_REQUEST_LABEL.fullmatch(guarded[1]):
            continue
        if dispatch_inputs_are_empty and disjunct[0] == "ref" and disjunct[1].startswith("inputs."):
            continue
        return "has no top-level fork pull-request branch"
    return "has no top-level fork pull-request branch"


# `(<fork branch> && '<label>' || fromJSON(vars.RUNNER_POOLS).<pool>)`: a pool read that carries its own fork
# branch. A fork evaluates it as '<label>', so the gate reads it as that literal.
FORK_WRAPPED_POOL_READ = re.compile(
    r"\(github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name != "
    r"github\.repository && ('blacksmith-[^']+') \|\| fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+\)"
    # The one Linux label's group (scripts/ci/one_linux_label.py): a fork takes GitHub-hosted 'ubuntu-24.04'.
    r"|\(github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name != "
    r"github\.repository && ('ubuntu-24\.04') \|\| 'cmux-linux'\)"
)
# A route whose owned fallback is itself behind the macOS Blacksmith switch.
# The fork branch still wins before the fallback; reduce the whole expression
# to that branch so the detector does not mistake the guarded owner route for
# an unguarded fork path. Since #43860 the fallback of some routes starts with
# the switch's `pr-rescue` read: that clause is optional here, as an exact text.
# The fork's label is Blacksmith or, since #68244 retired those, GitHub-hosted macos-NN.
FORK_WRAPPED_GUARDED_POOL_READ = re.compile(
    r"\((github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name != "
    r"github\.repository && '(?:blacksmith-[^']+|macos-\d+)') \|\| "
    r"\((?:\(vars\.CI_BLACKSMITH_MACOS != 'pr-rescue' \|\| github\.run_attempt < 2 \|\| "
    r"github\.event_name != 'pull_request' && \(github\.event_name != 'workflow_dispatch' \|\| "
    r"!contains\(fromJSON\('\[\"github-actions\[bot\]\",\"cmux-bot\[bot\]\"\]'\), github\.triggering_actor\) \|\| "
    r"inputs\.same_tree_origin != '' && inputs\.same_tree_origin != 'pull_request' \|\| "
    r"inputs\.dev_daily == true \|\| inputs\.tip_swift_suite == true \|\| inputs\.tip_daemon_suite == true \|\| "
    r"inputs\.base_tier == true \|\| inputs\.no_reuse == true\)\) && )?"
    r"vars\.CI_BLACKSMITH_MACOS != 'on' && "
    r"(?:vars\.CI_SIDE_LANE_RUNNER|\(vars\.CI_SIDE_LANE_LABELS != '' && fromJSON\(vars\.CI_SIDE_LANE_LABELS\) \|\| "
    r"vars\.CI_SIDE_LANE_RUNNER\)) \|\| "
    r"fromJSON\(vars\.RUNNER_POOLS\)\.[A-Za-z0-9_]+\)\)"
)


def fork_pull_request_gate_error(
    line: str,
    selector: re.Pattern[str] = OWNED_RUNNER_SELECTOR,
    dispatch_inputs_are_empty: bool = False,
) -> str | None:
    """Why a fork PR into manaflow-ai could reach an owned runner label, if it can.

    Each `${{ }}` reading a selector must lead its top-level `||` chain with
    `github.event_name == 'pull_request' && <head.repo.full_name !=
    github.repository> && '<hosted or Blacksmith label>'`. Only guarded
    literals (such as the owner branch) may come first. A fork branch nested
    under another condition does not count: when that condition is false the
    expression falls through to whatever follows.
    """
    if not selector.search(line):
        return None
    line = FORK_WRAPPED_GUARDED_POOL_READ.sub(r"\1", line)
    line = FORK_WRAPPED_POOL_READ.sub(lambda m: m.group(1) or m.group(2), line)
    try:
        outside = EXPRESSION.sub("", line)
    except gh_expressions.Unterminated:
        return "has a ${{ that does not end on its line, which the guard cannot read"
    if selector.search(outside):
        return "reads a runner selector outside a ${{ }} expression"
    for expression in EXPRESSION.findall(line):
        try:
            node = parse_expression(expression)
        except ExpressionSyntaxError as error:
            return f"has an expression the guard cannot parse ({error})"
        error = _runner_value_error(node, selector, dispatch_inputs_are_empty)
        if error:
            return error
    return None


def excludes_fork_pull_request(condition: object) -> bool:
    """Prove a job cannot start on a fork PR; unknown conditions stay checked.

    Only evaluate facts guaranteed by a fork pull_request event. In particular,
    a same-repository comparison somewhere in an OR is not itself a gate.
    """
    if isinstance(condition, bool):
        return not condition
    if not isinstance(condition, str) or not condition.strip():
        return False
    source = condition.strip()
    if source.startswith("${{") and source.endswith("}}"):
        source = source[3:-2].strip()

    def known(node: tuple) -> bool | None:
        kind = node[0]
        if kind in ("and", "or"):
            values = [known(child) for child in node[1]]
            decisive = kind == "or"
            if decisive in values:
                return decisive
            if all(value is not None for value in values):
                return not decisive
        elif kind == "not":
            value = known(node[1])
            return None if value is None else not value
        elif kind == "literal" and node[1] in ("true", "false"):
            return node[1] == "true"
        elif kind == "cmp" and node[1] in ("==", "!="):
            left, right = node[2:]
            if left == ("ref", "github.repository"):
                left, right = right, left
            if (left == ("ref", "github.event.pull_request.head.repo.full_name")
                    and right == ("ref", "github.repository")):
                return node[1] == "!="
            if right == ("ref", "github.event_name"):
                left, right = right, left
            if (left == ("ref", "github.event_name") and right[0] == "literal"
                    and right[1].startswith("'")):
                event = right[1][1:-1].replace("''", "'").lower()
                return (event == "pull_request") == (node[1] == "==")
        return None

    try:
        return known(parse_expression(source)) is False
    except ExpressionSyntaxError:
        return False


def fork_excluded_job_lines(text: str) -> set[int]:
    """Whole source lines belonging only to jobs proven unreachable by forks.

    Use YAML marks, not indentation/header regexes: quoted keys and alternate
    indentation must not leak an exemption into a sibling. Aliases can share
    source with an unguarded consumer, so leave those workflows fully checked.
    Inline/flow mappings likewise remain checked rather than exempting a line
    that could contain another job or workflow-level value.
    """
    jobs = workflow_jobs.jobs(text)
    if any(isinstance(token, yaml.tokens.AliasToken) for token in yaml.scan(text)):
        return set()
    document = yaml.compose(text)
    excluded = set()
    for key, value in document.value:
        if key.value != "jobs" or not isinstance(value, yaml.MappingNode) or value.flow_style:
            continue
        for job_key, job_value in value.value:
            if (isinstance(job_value, yaml.MappingNode) and not job_value.flow_style
                    and excludes_fork_pull_request(jobs[job_key.value].get("if"))):
                excluded.update(range(job_key.start_mark.line + 2, job_value.end_mark.line + 1))
    return excluded


# Owned Macs take our own branches' jobs (Leo, 2026-11-19: "if we literally dont allow forks to run on ours
# automatically/require qpproval each time for external ci running"), so no route may hand a fork head one.
# OWNED_RUNNER_SELECTOR above names the variables that can hold an owned label; a picker job's output
# (`needs.<job>.outputs.*`) can hold one too, and nothing checked those. A runs-on may read a picker output
# ahead of its top-level fork branch only when a fork pull request cannot set it to an owned label:
#   - the picker job's own `if` proves it never starts on a fork pull request (excludes_fork_pull_request), so
#     on a fork run its outputs are empty and the expression falls through to the fork branch; or
#   - it is listed here with why that picker never names an owned label for a fork head.
# Any other picker read ahead of the fork branch fails, so a new picker must do one or the other.
PICKER_OUTPUT = re.compile(r"needs\.([A-Za-z0-9_-]+)\.outputs\.[A-Za-z0-9_]+", re.IGNORECASE)
FORK_SAFE_PICKER_OUTPUTS = {
    ("ci-macos.yml", "macos-compile-admission"): (
        "its `runner` output is CMUX_PRODUCT_RUNNER, which restates admission's own runs-on; that runs-on reads "
        "inputs.pr_runner, so the gate above already holds it to the fork branch first (Blacksmith for a fork)"
    ),
}


def _top_level_disjuncts_before_fork_branch(node: tuple) -> list[tuple]:
    """The top-level `||` operands a fork run evaluates before the fork branch (all of them when there is none)."""
    disjuncts = node[1] if node[0] == "or" else [node]
    before: list[tuple] = []
    for disjunct in disjuncts:
        if _is_fork_pull_request_branch(disjunct):
            break
        before.append(disjunct)
    return before


def picker_reads_before_fork_branch(runs_on: str) -> list[str]:
    """Picker job names whose outputs a runs-on reads ahead of its fork branch. Raises ExpressionSyntaxError."""
    jobs: list[str] = []
    for expression in EXPRESSION.findall(runs_on):
        for disjunct in _top_level_disjuncts_before_fork_branch(parse_expression(expression)):
            for ref in _refs(disjunct):
                match = PICKER_OUTPUT.fullmatch(ref)
                if match and match.group(1) not in jobs:
                    jobs.append(match.group(1))
    return jobs


def fork_unsafe_picker_errors(name: str, text: str,
                              allowed: dict[tuple[str, str], str] | None = None) -> tuple[list[str], set[tuple[str, str]]]:
    """(errors, the listed pickers used) for one workflow's runs-on values that a fork pull request evaluates."""
    allowed = FORK_SAFE_PICKER_OUTPUTS if allowed is None else allowed
    errors: list[str] = []
    used: set[tuple[str, str]] = set()
    jobs = workflow_jobs.jobs(text)
    for job_id, job in jobs.items():
        if excludes_fork_pull_request(job.get("if")):
            continue
        runs_on = workflow_jobs.runs_on(job)
        if not isinstance(runs_on, str) or "needs." not in runs_on:
            continue
        try:
            pickers = picker_reads_before_fork_branch(runs_on)
        except (ExpressionSyntaxError, gh_expressions.Unterminated) as error:
            errors.append(f"{name} {job_id}: runs-on has an expression the guard cannot parse ({error})")
            continue
        for picker in pickers:
            producer = jobs.get(picker)
            if producer is not None and excludes_fork_pull_request(producer.get("if")):
                continue
            if (name, picker) in allowed:
                used.add((name, picker))
                continue
            errors.append(
                f"{name} {job_id}: runs-on reads needs.{picker}.outputs ahead of the fork pull-request branch, "
                f"and job {picker} can run on a fork pull request; gate {picker} to same-repository heads, "
                "put the fork branch first, or list it in FORK_SAFE_PICKER_OUTPUTS with why"
            )
    return errors, used


def pull_request_workflows() -> list[Path]:
    result: list[Path] = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        text = path.read_text(encoding="utf-8")
        if re.search(r"(?m)^  pull_request:\s*(?:$|\[|\{)", text):
            result.append(path)
    return result


def has_workflow_call_trigger(text: str) -> bool:
    """A reusable workflow's `inputs` come from its caller, even on pull_request.

    Any uncommented mention counts, so a flow-style or oddly indented `on:`
    fails closed.
    """
    return bool(re.search(r"(?m)^[^#\n]*\bworkflow_call\b", text))


def triggers_block(text: str) -> str:
    """The `on:` block, so `  issues: write` under `permissions:` does not count."""
    match = re.search(r"(?ms)^(?:on|\"on\"|'on'):(.*?)(?=^\S|\Z)", text)
    return match.group(1) if match else ""


def outsider_triggered_workflows() -> list[Path]:
    return [
        path
        for path in sorted(WORKFLOWS.glob("*.y*ml"))
        if OUTSIDER_TRIGGER.search(triggers_block(path.read_text(encoding="utf-8")))
    ]


def job_conditions(text: str) -> dict[str, str]:
    """Job id -> its job-level `if` (folded to one line; "" when absent)."""
    lines = text.splitlines()
    try:
        start = next(i for i, line in enumerate(lines) if re.match(r"^jobs:\s*$", line))
    except StopIteration:
        return {}
    conditions: dict[str, str] = {}
    job = None
    collecting = False
    for line in lines[start + 1:]:
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        match = re.match(r"^  ([A-Za-z0-9_-]+):\s*$", line)
        if match:
            job, collecting = match.group(1), False
            conditions[job] = ""
            continue
        if job is None or (line and not line.startswith(" ")):
            break
        key = re.match(r"^    ([A-Za-z0-9_-]+):\s?(.*)$", line)
        if key:
            collecting = key.group(1) == "if"
            if collecting:
                conditions[job] = key.group(2).strip()
            continue
        if collecting and line.startswith("      "):
            conditions[job] += " " + line.strip()
    return {job: " ".join(value.split()) for job, value in conditions.items()}


def every_job_gated(text: str, gate: str) -> bool:
    conditions = job_conditions(text)
    return bool(conditions) and all(gate in condition for condition in conditions.values())


def outsider_runner_errors(name: str, text: str) -> list[str]:
    """Every runner must be a hosted literal or the trusted ephemeral selector.

    Unless every job holds SAME_REPOSITORY_GATE: then no fork-started run can
    start any job, and owned runners are fine.
    """
    errors: list[str] = []
    if every_job_gated(text, SAME_REPOSITORY_GATE):
        return errors
    for number, line in enumerate(text.splitlines(), start=1):
        if line.lstrip().startswith("#"):
            continue
        if OWNED_RUNNER_SELECTOR.search(line):
            errors.append(f"{name}:{number} reads a runner selector: {line.strip()}")
        elif (re.match(r"^\s*runs-on:", line) and not HOSTED_LITERAL_RUNNER.match(line)
              and not trusted_runner_line(name, line) and not OUTSIDER_JIT_LINE.match(line)):
            errors.append(f"{name}:{number} is not a GitHub-hosted label: {line.strip()}")
    return errors


def workflow_run_gate_errors(name: str, text: str) -> list[str]:
    """A workflow_run follower of an outsider-triggered workflow gates on the head repository."""
    if not re.search(r"(?<![\w-])workflow_run(?![\w-])", triggers_block(text)):
        return []
    sources = re.search(r"(?m)^\s+SOURCE_WORKFLOW_PATHS:\s*(.+?)\s*$", text)
    paths = re.split(r"[\s,]+", sources.group(1)) if sources else []
    outsider = [
        path for path in paths
        if path and (ROOT / path).is_file()
        and OUTSIDER_TRIGGER.search(triggers_block((ROOT / path).read_text(encoding="utf-8")))
    ]
    if not outsider:
        return []
    return [
        f"{name}: job {job} follows {', '.join(outsider)} (pull_request_target) without `{WORKFLOW_RUN_GATE}`"
        for job, condition in job_conditions(text).items()
        if WORKFLOW_RUN_GATE not in condition
    ]


def fork_exercised_workflows(roots: list[Path] | None = None) -> list[Path]:
    """PR workflows plus every local reusable workflow reachable from them."""
    pending = list(pull_request_workflows() if roots is None else roots)
    seen: set[Path] = set()
    while pending:
        path = pending.pop()
        if path in seen:
            continue
        seen.add(path)
        text = path.read_text(encoding="utf-8")
        for name in LOCAL_WORKFLOW_CALL.findall(text):
            called = WORKFLOWS / name
            if called.is_file() and called not in seen:
                pending.append(called)
    return sorted(seen)


def pull_request_selects(line: str, family: str) -> bool:
    """True when `github.event_name == 'pull_request'` selects a hosted label."""
    return bool(
        re.search(
            r"github\.event_name == 'pull_request' && '" + family + r"-[^']+'",
            line,
        )
    )


def _gated_expression(expression: str, explicit_input_first: bool = False) -> bool:
    """True when a `${{ }}` body picks a GitHub-hosted label first outside manaflow-ai.

    With `explicit_input_first`, a leading `inputs.X ||` is allowed: an input
    someone set explicitly wins, and its default is checked on its own line.
    """
    body = expression.strip()
    if body.startswith("startsWith("):
        body = body[len("startsWith("):]
    if explicit_input_first:
        body = re.sub(r"^(?:inputs\.[A-Za-z0-9_-]+ \|\| )+", "", body)
    if body.startswith(FORK_BRANCHES):
        return True
    # Pull-request workflows may use the full head-repository fork guard
    # before a Blacksmith fallback; it is equivalent to the owner branch for
    # this zero-configuration check.
    return bool(re.match(
        r"github\.event_name == 'pull_request' && github\.event\.pull_request\.head\.repo\.full_name"
        r" != github\.repository && '[^']+'",
        body,
    ))


def ungated_blacksmith_labels(name: str, text: str) -> list[str]:
    """Blacksmith labels a zero-configuration run outside manaflow-ai could select.

    A label is fine when every `${{ }}` holding it starts with the owner fork
    branch, when it sits in a job whose `if:` is the owner check, when it is a
    matrix row whose `hosted_runner` a fork branch picks instead, or when it is a
    dispatch input's default or choice and every `runs-on:` reading that input
    starts with the fork branch.
    """
    lines = text.splitlines()
    owner_only_jobs: set[str] = set()
    job = None
    for raw in lines:
        header = JOB_HEADER.match(raw)
        if header:
            job = header.group(1)
        elif job and raw.strip() == OWNER_ONLY_JOB_IF and raw.startswith("    if:"):
            owner_only_jobs.add(job)

    def input_is_translated(input_name: str) -> bool:
        read = re.compile(rf"inputs\.{re.escape(input_name)}\b")
        for raw in lines:
            if not re.match(r"^\s*runs-on:", raw):
                continue
            try:
                found = EXPRESSION.findall(raw)
            except gh_expressions.Unterminated:
                return False  # a runs-on whose `${{` ends on a later line: not shown translated
            for expression in found:
                if read.search(expression) and not _gated_expression(expression):
                    return False
        return True

    matrix_branch = FORK_MACOS_MATRIX_BRANCH in text
    errors: list[str] = []
    job = None
    current_input = None
    in_options = False
    for number, raw in enumerate(lines, start=1):
        stripped = raw.strip()
        header = JOB_HEADER.match(raw)
        if header:
            job = header.group(1)
        input_header = INPUT_HEADER.match(raw)
        if input_header:
            current_input = input_header.group(1)
        if stripped.startswith("options:"):
            in_options = True
            continue
        if in_options and not stripped.startswith("- "):
            in_options = False
        if stripped.startswith("#") or not BLACKSMITH_LABEL.search(BLACKSMITH_RUNNER_NAME_CHECK.sub("", raw)):
            continue
        if job in owner_only_jobs or (name, stripped) in UNGATED_BLACKSMITH_ALLOWED:
            continue
        if name == "nightly.yml" and job in RELEASE_PUBLICATION_JOBS:
            continue
        if matrix_branch and re.search(r'"hosted_runner":\s*"macos-[^"]+"', raw):
            continue
        label = BLACKSMITH_LABEL.search(raw).group(0)
        dispatch_value = (in_options and stripped == f"- {label}") or stripped == f"default: {label}"
        if dispatch_value and current_input and (
            input_is_translated(current_input)
            or (name, current_input) in UNTRANSLATED_DISPATCH_INPUTS
        ):
            continue
        try:
            # A `${{` that does not end on this line is read as not gated: the error below names it.
            expressions = [e for e in EXPRESSION.findall(raw) if BLACKSMITH_LABEL.search(e)]
            outside = EXPRESSION.sub("", raw)
        except gh_expressions.Unterminated:
            expressions, outside = [], raw
        if expressions and all(_gated_expression(e, explicit_input_first=True) for e in expressions):
            # A label outside every expression (e.g. `group: blacksmith-...-${{ }}`)
            # is still selectable.
            if not BLACKSMITH_LABEL.search(outside):
                continue
        errors.append(
            f"{name}:{number}: {label} is selectable outside manaflow-ai, where no "
            f"Blacksmith runner exists; start the expression with the owner fork branch, "
            f"e.g. ${{{{ {FORK_LINUX_BRANCH} || ... }}}}"
        )
    return errors
