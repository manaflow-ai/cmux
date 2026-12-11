#!/usr/bin/env python3
"""Behavioral tests for the reusable-workflow permission guard.

Regression test for https://github.com/manaflow-ai/cmux/issues/12149: release.yml called
ios-screenshots.yml, which declared `actions: write` while the caller granted no `actions`
scope at all. GitHub refused the whole release workflow at parse time (startup_failure), so a
v* tag push could not build. The guard under test reproduces GitHub's rule for every local
`uses: ./.github/workflows/*.yml` call so that shape can never land again.
"""

from __future__ import annotations

import importlib.util
import re
import subprocess
import sys
import tempfile
import textwrap
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
CHECKER = ROOT / "scripts" / "ci" / "check_reusable_workflow_permissions.py"
WORKFLOWS_DIR = ROOT / ".github" / "workflows"
CI_WORKFLOW = WORKFLOWS_DIR / "ci.yml"
CI_GUARDS_WORKFLOW = WORKFLOWS_DIR / "ci-guards.yml"

sys.path.insert(0, str(CHECKER.parent))
import check_reusable_workflow_permissions as module  # noqa: E402

# The manaflow-ai/cmux Actions setting "Workflow permissions" is "Read and write" (verified via
# `gh api repos/manaflow-ai/cmux/actions/permissions/workflow` on 2026-09-08). It only matters for
# callers that declare no `permissions` block anywhere; every current caller declares one.
REPOSITORY_DEFAULT_WORKFLOW_PERMISSIONS = "write"

_keepalive: list[tempfile.TemporaryDirectory[str]] = []


def workflows_tree(files: dict[str, str]) -> Path:
    tmp = tempfile.TemporaryDirectory(prefix="cmux-reusable-perms-")
    _keepalive.append(tmp)
    workflows = Path(tmp.name) / ".github" / "workflows"
    workflows.mkdir(parents=True)
    for name, text in files.items():
        (workflows / name).write_text(textwrap.dedent(text), encoding="utf-8")
    return workflows


def run_cli(workflows: Path, *, default: str = "write", verbose: bool = False) -> subprocess.CompletedProcess[str]:
    command = [
        sys.executable,
        str(CHECKER),
        "--workflows-dir",
        str(workflows),
        "--default-workflow-permissions",
        default,
    ]
    if verbose:
        command.append("--verbose")
    return subprocess.run(command, capture_output=True, text=True, check=False)


def check(files: dict[str, str], *, default: str = "write") -> tuple[list, list[str]]:
    return module.check_workflows_dir(workflows_tree(files), default)


def failures_for(files: dict[str, str], *, default: str = "write") -> list[str]:
    return check(files, default=default)[1]


RELEASE_SHAPE_BEFORE_FIX = {
    # release.yml as of main on 2026-09-08 (permissions and the reusable call, verbatim shape).
    "release.yml": """\
        name: Release macOS app

        on:
          push:
            tags:
              - "v*"
          workflow_dispatch:

        permissions:
          contents: write
          attestations: write
          id-token: write

        jobs:
          generate-ios-screenshots:
            name: Generate iOS App Store screenshots
            uses: ./.github/workflows/ios-screenshots.yml
            with:
              ref: ${{ github.ref }}
              languages: "en-US,de-DE,fr-FR,ar-SA,es-ES,zh-Hant,zh-Hans,ko,ja"
              upload: false
            secrets: inherit

          build-sign-notarize:
            needs:
              - generate-ios-screenshots
            runs-on: macos-26
            steps:
              - run: echo build
        """,
    # ios-screenshots.yml as of main on 2026-09-08: the callee asked for a scope the caller lacks.
    "ios-screenshots.yml": """\
        name: iOS App Store screenshots

        on:
          workflow_call:
            inputs:
              ref:
                type: string
                default: ""
          workflow_dispatch:
        permissions:
          contents: read
          actions: write

        jobs:
          screenshots:
            runs-on: macos-26
            steps:
              - uses: actions/checkout@v6
              - run: fastlane screenshots
        """,
}


RELEASE_SHAPE_BEFORE_FIX = {name: textwrap.dedent(text) for name, text in RELEASE_SHAPE_BEFORE_FIX.items()}


def test_issue_12149_release_shape_is_rejected_before_any_job_runs() -> None:
    result = run_cli(workflows_tree(RELEASE_SHAPE_BEFORE_FIX))

    assert result.returncode == 1, result
    assert "PASS" not in result.stdout, result.stdout
    failure = result.stderr
    assert "release.yml: job 'generate-ios-screenshots' uses ./.github/workflows/ios-screenshots.yml" in failure, failure
    assert "requests 'actions: write' (ios-screenshots.yml workflow-level permissions)" in failure, failure
    assert "only allows 'actions: none' (release.yml workflow-level permissions)" in failure, failure
    assert "1 reusable-workflow permission mismatch(es) across 1 local call site(s)" in failure, failure


def test_callee_that_keeps_or_reduces_the_grant_passes() -> None:
    fixed = dict(RELEASE_SHAPE_BEFORE_FIX)
    fixed["ios-screenshots.yml"] = fixed["ios-screenshots.yml"].replace("  actions: write\n", "")

    result = run_cli(workflows_tree(fixed), verbose=True)

    assert result.returncode == 0, result
    assert result.stderr == "", result.stderr
    assert "PASS: every local reusable-workflow call stays within its caller's permissions (1 call site(s) in 1 caller workflow(s))" in result.stdout, result.stdout
    assert "request: contents: read" in result.stdout, result.stdout


def test_callee_job_level_permissions_count_even_when_the_job_is_gated() -> None:
    # Mirrors cmux-tui-build-package.yml: its attest job is optional at runtime, but GitHub still
    # validates the declared job-level ceiling against the caller (see 4b9720dc750).
    callee = """\
        on:
          workflow_call:
        permissions: {}
        jobs:
          build:
            permissions:
              contents: read
            runs-on: ubuntu-latest
            steps:
              - run: echo build
          attest:
            if: ${{ false }}
            permissions:
              contents: read
              id-token: write
              attestations: write
            runs-on: ubuntu-latest
            steps:
              - run: echo attest
        """
    caller_without_ceiling = textwrap.dedent("""\
        on: push
        permissions: {}
        jobs:
          package:
            permissions:
              contents: read
            uses: ./.github/workflows/package.yml
        """)
    failures = failures_for({"caller.yml": caller_without_ceiling, "package.yml": callee})
    assert len(failures) == 2, failures
    assert any("requests 'id-token: write' (package.yml job 'attest' permissions)" in f for f in failures), failures
    assert any("requests 'attestations: write' (package.yml job 'attest' permissions)" in f for f in failures), failures
    assert all("only allows" in f and "(caller.yml job 'package' permissions)" in f for f in failures), failures

    caller_with_ceiling = caller_without_ceiling.replace(
        "      contents: read\n", "      contents: read\n      id-token: write\n      attestations: write\n"
    )
    assert failures_for({"caller.yml": caller_with_ceiling, "package.yml": callee}) == []


def test_caller_job_block_replaces_the_workflow_block_entirely() -> None:
    caller = """\
        on: push
        permissions:
          contents: write
          packages: write
        jobs:
          call:
            permissions:
              contents: read
            uses: ./.github/workflows/callee.yml
        """
    callee = """\
        on:
          workflow_call:
        permissions:
          contents: read
          packages: read
        jobs:
          run:
            runs-on: ubuntu-latest
            steps:
              - run: echo hi
        """
    failures = failures_for({"caller.yml": caller, "callee.yml": callee})

    assert len(failures) == 1, failures
    assert "requests 'packages: read' (callee.yml workflow-level permissions)" in failures[0], failures
    assert "only allows 'packages: none' (caller.yml job 'call' permissions)" in failures[0], failures


def test_callee_without_any_permissions_block_inherits_the_caller() -> None:
    caller = """\
        on: push
        permissions:
          contents: read
        jobs:
          call:
            uses: ./.github/workflows/callee.yml
        """
    callee = """\
        on:
          workflow_call:
        jobs:
          one:
            runs-on: ubuntu-latest
            steps:
              - run: echo one
          two:
            runs-on: ubuntu-latest
            steps:
              - run: echo two
        """
    edges, failures = check({"caller.yml": caller, "callee.yml": callee})

    assert failures == []
    assert len(edges) == 1 and edges[0].requests == (), edges


def test_shorthand_permission_blocks() -> None:
    def caller(block: str) -> str:
        return f"""\
            on: push
            permissions: {block}
            jobs:
              call:
                uses: ./.github/workflows/callee.yml
            """

    def callee(block: str) -> str:
        return f"""\
            on:
              workflow_call:
            permissions: {block}
            jobs:
              run:
                runs-on: ubuntu-latest
                steps:
                  - run: echo hi
            """

    read_all_vs_contents_read = failures_for({"caller.yml": caller("{ contents: read }"), "callee.yml": callee("read-all")})
    assert any("requests 'actions: read'" in f and "only allows 'actions: none'" in f for f in read_all_vs_contents_read), read_all_vs_contents_read
    assert not any("'contents: read'" in f and "only allows" in f for f in read_all_vs_contents_read), read_all_vs_contents_read

    assert failures_for({"caller.yml": caller("write-all"), "callee.yml": callee("read-all")}) == []
    assert failures_for({"caller.yml": caller("write-all"), "callee.yml": callee("write-all")}) == []
    assert failures_for({"caller.yml": caller("{}"), "callee.yml": callee("{}")}) == []

    nothing_vs_contents_read = failures_for({"caller.yml": caller("{}"), "callee.yml": callee("{ contents: read }")})
    assert len(nothing_vs_contents_read) == 1, nothing_vs_contents_read
    assert "requests 'contents: read'" in nothing_vs_contents_read[0] and "only allows 'contents: none'" in nothing_vs_contents_read[0], nothing_vs_contents_read


def test_caller_without_permissions_uses_the_repository_default() -> None:
    caller = """\
        on: push
        jobs:
          call:
            uses: ./.github/workflows/callee.yml
        """

    def callee(scope: str, level: str) -> str:
        return f"""\
            on:
              workflow_call:
            permissions:
              {scope}: {level}
            jobs:
              run:
                runs-on: ubuntu-latest
                steps:
                  - run: echo hi
            """

    contents_write = {"caller.yml": caller, "callee.yml": callee("contents", "write")}
    assert failures_for(contents_write, default="write") == []
    restricted = failures_for(contents_write, default="read")
    assert len(restricted) == 1 and "repository default workflow permissions (read)" in restricted[0], restricted

    # The default token never carries id-token, whichever repository setting applies.
    for default in ("write", "read"):
        id_token = failures_for({"caller.yml": caller, "callee.yml": callee("id-token", "write")}, default=default)
        assert len(id_token) == 1 and "only allows 'id-token: none'" in id_token[0], (default, id_token)
        # metadata: read is always available.
        assert failures_for({"caller.yml": caller, "callee.yml": callee("metadata", "read")}, default=default) == []


def test_nested_calls_are_checked_with_the_intermediate_job_grant() -> None:
    top = textwrap.dedent("""\
        on: push
        permissions:
          contents: read
          id-token: write
        jobs:
          call:
            uses: ./.github/workflows/middle.yml
        """)
    middle_without_ceiling = textwrap.dedent("""\
        on:
          workflow_call:
        permissions:
          contents: read
        jobs:
          inner:
            uses: ./.github/workflows/leaf.yml
        """)
    leaf = """\
        on:
          workflow_call:
        permissions:
          contents: read
          id-token: write
        jobs:
          run:
            runs-on: ubuntu-latest
            steps:
              - run: echo leaf
        """
    edges, failures = check({"top.yml": top, "middle.yml": middle_without_ceiling, "leaf.yml": leaf})

    assert [(edge.caller.name, edge.job, edge.callee.name) for edge in edges] == [
        ("top.yml", "call", "middle.yml"),
        ("middle.yml", "inner", "leaf.yml"),
    ], edges
    assert len(failures) == 1, failures
    assert "middle.yml (reached via top.yml): job 'inner' uses ./.github/workflows/leaf.yml" in failures[0], failures
    assert "requests 'id-token: write' (leaf.yml workflow-level permissions)" in failures[0], failures
    assert "only allows 'id-token: none' (middle.yml workflow-level permissions)" in failures[0], failures

    middle_with_ceiling = middle_without_ceiling.replace(
        "  inner:\n", "  inner:\n    permissions:\n      contents: read\n      id-token: write\n"
    )
    assert failures_for({"top.yml": top, "middle.yml": middle_with_ceiling, "leaf.yml": leaf}) == []

    # The intermediate job's own ceiling is itself a request against the top-level caller.
    top_without_id_token = top.replace("  id-token: write\n", "")
    outer = failures_for({"top.yml": top_without_id_token, "middle.yml": middle_with_ceiling, "leaf.yml": leaf})
    assert any("top.yml: job 'call' uses ./.github/workflows/middle.yml" in f and "(middle.yml job 'inner' permissions)" in f for f in outer), outer


def test_external_reusable_workflows_are_skipped() -> None:
    caller = """\
        on: push
        permissions: {}
        jobs:
          external:
            uses: octo-org/octo-repo/.github/workflows/build.yml@v1
          action_step:
            runs-on: ubuntu-latest
            steps:
              - uses: actions/checkout@v6
        """
    edges, failures = check({"caller.yml": caller})

    assert edges == [] and failures == []


def test_missing_local_callee_fails() -> None:
    caller = """\
        on: push
        permissions:
          contents: read
        jobs:
          call:
            uses: ./.github/workflows/does-not-exist.yml
        """
    failures = failures_for({"caller.yml": caller})

    assert len(failures) == 1 and "does-not-exist.yml, but that workflow file does not exist" in failures[0], failures


def test_reader_ignores_lookalike_text_and_accepts_github_yaml_shapes() -> None:
    callee = (
        "---\r\n"
        "name: shapes\r\n"
        "on:\r\n"
        "  push:\r\n"
        "    branches:\r\n"
        "    - main\r\n"
        "  workflow_call:\r\n"
        '"permissions": { contents: read }  # flow mapping, quoted key, inline comment\r\n'
        "jobs:\r\n"
        "  run:\r\n"
        "    runs-on: ubuntu-latest\r\n"
        "    steps:\r\n"
        "      - name: Print a permissions block that must not be read as one\r\n"
        "        run: |\r\n"
        "          cat <<'EOF'\r\n"
        "          permissions:\r\n"
        "            actions: write\r\n"
        "          EOF\r\n"
        "      # a comment between steps\r\n"
        "      - run: echo 'permissions: write-all'\r\n"
        "  other:\r\n"
        "    permissions:\r\n"
        "      contents: read # trailing comment\r\n"
        "      packages: 'read'\r\n"
        "    runs-on: ubuntu-latest\r\n"
        "    steps:\r\n"
        "      - run: echo other\r\n"
    )
    caller = """\
        on: push
        permissions:
          contents: write
          packages: read
        jobs:
          call:
            uses: './.github/workflows/callee.yml'
            with:
              example: "value: with colon"
        """
    workflows = workflows_tree({"caller.yml": caller, "callee.yml": callee})
    parsed = module.parse_workflow(workflows / "callee.yml")

    assert parsed["permissions"] == {"contents": "read"}, parsed
    assert set(parsed["jobs"]) == {"run", "other"}, parsed
    assert parsed["jobs"]["other"]["permissions"] == {"contents": "read", "packages": "read"}, parsed
    assert "permissions" not in parsed["jobs"]["run"], parsed
    requests = module.callee_requests(parsed, "callee.yml")
    assert {(r.scope, r.level) for r in requests} == {("contents", 1), ("packages", 1)}, requests

    edges, failures = module.check_workflows_dir(workflows, "write")
    assert failures == [] and len(edges) == 1, (edges, failures)


MANUAL_REF_RESOLVER = WORKFLOWS_DIR / "resolve-dispatch-ref.yml"
MANUAL_REF_TARGETS = {
    "ios-screenshots.yml": {
        "screenshots": "ref: ${{ needs.resolve-ref.outputs.sha }}",
    },
    "iroh-release-gate.yml": {
        "tailscale-version-skew": "ref: ${{ needs.resolve-ref.outputs.sha }}",
    },
    "reload-build.yml": {
        "build": "ref: ${{ needs.resolve-ref.outputs.sha }}",
    },
}


def _workflow_job_block(workflow: str, name: str) -> str:
    marker = f"  {name}:\n"
    start = workflow.index(marker)
    match = re.search(r"(?m)^  [A-Za-z0-9_-]+:\n", workflow[start + len(marker) :])
    if match is None:
        return workflow[start:]
    return workflow[start : start + len(marker) + match.start()]


def test_shared_manual_ref_resolver_normalizes_to_full_sha() -> None:
    resolver = MANUAL_REF_RESOLVER.read_text(encoding="utf-8")

    assert "workflow_call:" in resolver
    assert "contents: read" in resolver
    assert "'cmux-linux'" in resolver
    assert "REQUESTED_REF: ${{ inputs.ref }}" in resolver
    assert "DEFAULT_SHA: ${{ github.sha }}" in resolver
    assert 'urllib.parse.quote(requested_ref, safe="")' in resolver
    assert 'f"https://api.github.com/repos/{repository}/commits/{encoded_ref}"' in resolver
    assert r'^[0-9a-f]{40}$' in resolver
    assert "value: ${{ jobs.resolve.outputs.sha }}" in resolver


def test_manual_macos_workflows_resolve_before_checkout() -> None:
    resolver_call = "uses: ./.github/workflows/resolve-dispatch-ref.yml"

    for filename, jobs in MANUAL_REF_TARGETS.items():
        workflow = (WORKFLOWS_DIR / filename).read_text(encoding="utf-8")
        assert resolver_call in workflow, filename
        assert "ref: ${{ inputs.ref }}" in _workflow_job_block(workflow, "resolve-ref"), filename
        assert "short SHA" in workflow, filename
        for job, resolved_ref in jobs.items():
            block = _workflow_job_block(workflow, job)
            assert "resolve-ref" in block, (filename, job)
            assert resolved_ref in block, (filename, job)
        assert "ref: ${{ inputs.ref || github.ref }}" not in workflow, filename


def test_repository_workflows_stay_within_their_callers_grants() -> None:
    result = run_cli(WORKFLOWS_DIR, default=REPOSITORY_DEFAULT_WORKFLOW_PERMISSIONS)

    assert result.returncode == 0, f"{result.stdout}\n{result.stderr}"
    assert result.stdout.startswith("PASS:"), result.stdout

    # Behavioral completeness: every local `uses:` job in the tree was actually checked.
    pattern = re.compile(r"^\s+uses:\s*['\"]?\./\.github/workflows/", re.MULTILINE)
    expected_calls = sum(len(pattern.findall(path.read_text(encoding="utf-8"))) for path in WORKFLOWS_DIR.glob("*.yml"))
    assert expected_calls > 0
    assert f"({expected_calls} call site(s) in" in result.stdout, (expected_calls, result.stdout)


def test_ci_runs_this_guard_in_workflow_guard_tests() -> None:
    text = CI_GUARDS_WORKFLOW.read_text(encoding="utf-8")
    match = re.search(r"(?ms)^  workflow-guard-tests:\n(.*?)(?=^  [A-Za-z0-9_-]+:\n|\Z)", text)
    assert match is not None, "workflow-guard-tests job missing from ci-guards.yml"

    # The ci leg runs it through the cmux.ci.guard workload profile.
    sys.path.insert(0, str(ROOT / "scripts" / "ci"))
    import workload_entrypoints

    job = match.group(1)
    reached = job + "".join(script for _, script in workload_entrypoints.entrypoints(job, ROOT))
    assert "python3 tests/test_ci_reusable_workflow_permissions.py" in reached, job


def test_issue_55503_a_second_caller_of_the_same_callee_without_its_grant_fails() -> None:
    # #55503's shape: base-coalesce.yml's coalesce job asks for actions: read (skipped by an `if:` on the
    # mark_failed call); cmux-tui-artifacts.yml's coalesce job granted it, its new coalesce-failed job, under the
    # workflow's `permissions: {}`, did not. GitHub failed every run of the caller at startup, with no check posted.
    callee = """\
        on:
          workflow_call:
            inputs:
              mark_failed:
                type: boolean
                default: false
        permissions: {}
        jobs:
          coalesce:
            if: ${{ !inputs.mark_failed }}
            permissions:
              actions: read
            runs-on: ubuntu-latest
            steps:
              - run: echo decide
          mark:
            if: ${{ inputs.mark_failed }}
            runs-on: ubuntu-latest
            steps:
              - run: echo mark
        """
    caller = textwrap.dedent("""\
        on: push
        permissions: {}
        jobs:
          coalesce:
            permissions:
              actions: read
            uses: ./.github/workflows/base-coalesce.yml
          coalesce-failed:
            needs: [coalesce]
            uses: ./.github/workflows/base-coalesce.yml
            with:
              mark_failed: true
        """)
    failures = failures_for({"artifacts.yml": caller, "base-coalesce.yml": callee})
    assert len(failures) == 1, failures
    assert "job 'coalesce-failed'" in failures[0] and "requests 'actions: read'" in failures[0], failures
    fixed = caller.replace("    needs: [coalesce]\n", "    needs: [coalesce]\n    permissions:\n      actions: read\n")
    assert failures_for({"artifacts.yml": fixed, "base-coalesce.yml": callee}) == []


def test_every_pull_request_head_runs_the_check_over_every_workflow() -> None:
    # A PR's own CI often runs none of the workflows it changes, so the check runs in the pr router's route job
    # (every head into feat-cmux-next), over the merge commit's whole .github/workflows.
    router = (WORKFLOWS_DIR / "pr-router.yml").read_text(encoding="utf-8")
    route = router.split("\n  route:\n", 1)[1].split("\n  size-budget:\n", 1)[0]
    assert "            .github/workflows/\n" in route, "the route job's sparse checkout lacks .github/workflows/"
    assert "python3 -I scripts/ci/check_reusable_workflow_permissions.py --workflows-dir .github/workflows" in route
    assert route.index("check_reusable_workflow_permissions.py --workflows-dir") < route.index("pr_router.py route")




GATE = ROOT / "scripts" / "cmux-next" / "prepush-gate.py"


def _gate():
    gate_spec = importlib.util.spec_from_file_location("cmux_prepush_gate_for_perms", GATE)
    assert gate_spec and gate_spec.loader
    gate = importlib.util.module_from_spec(gate_spec)
    sys.modules[gate_spec.name] = gate
    gate_spec.loader.exec_module(gate)
    return gate


def test_prepush_gate_refuses_a_push_that_adds_a_startup_failure() -> None:
    """2026-11-25 #55503: base-coalesce's coalesce job gained `actions: read` (if-gated) and two callers granted none;
    every feat-cmux-next run of both ended startup_failure. This detector then ran only in ci.yml's guard group, which a
    feat-cmux-next pull request without full-ci never starts; the pre-push gate (REUSABLE_PERMS_CHECK) runs it locally
    and names only what the push adds."""
    gate = _gate()
    tmp = tempfile.TemporaryDirectory()
    _keepalive.append(tmp)
    repo = Path(tmp.name)
    env_git = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
    subprocess.run(["git", "init", "-q", str(repo)], check=True)
    workflows = repo / ".github" / "workflows"
    workflows.mkdir(parents=True)
    callee = textwrap.dedent("""\
        on:
          workflow_call: {}
        permissions: {}
        jobs:
          gated:
            if: ${{ false }}
            runs-on: ubuntu-latest
            permissions:
              actions: %s
            steps:
              - run: "true"
        """)
    caller = textwrap.dedent("""\
        on: push
        permissions: {}
        jobs:
          call:
            uses: ./.github/workflows/callee.yml
        """)

    def commit(callee_scope: str) -> str:
        (workflows / "callee.yml").write_text(callee % callee_scope)
        (workflows / "caller.yml").write_text(caller)
        subprocess.run([*env_git, "add", "-A"], check=True)
        subprocess.run([*env_git, "commit", "-qm", callee_scope], check=True)
        return subprocess.run([*env_git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()

    base = commit("none")
    broken = commit("read")
    found = gate.reusable_perms_drift(repo, base, broken)
    assert len(found) == 1 and "caller.yml: job 'call'" in found[0] and "actions: read" in found[0], found
    # A failure the base already had is the base's, not this push's: another workflow edit pushes through.
    (workflows / "other.yml").write_text("on: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: \"true\"\n")
    subprocess.run([*env_git, "add", "-A"], check=True)
    subprocess.run([*env_git, "commit", "-qm", "other"], check=True)
    again = subprocess.run([*env_git, "rev-parse", "HEAD"], check=True, capture_output=True, text=True).stdout.strip()
    assert gate.reusable_perms_drift(repo, broken, again) == []
    # A push that changes no workflow reads nothing.
    (repo / "README").write_text("x")
    subprocess.run([*env_git, "add", "-A"], check=True)
    subprocess.run([*env_git, "commit", "-qm", "readme"], check=True)
    assert gate.reusable_perms_drift(repo, again, "HEAD") == []


def test_prepush_workflow_archive_never_follows_links_or_needs_extraction_filters() -> None:
    from unittest import mock

    gate = _gate()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        env = git_fixture_env.fixture_env()
        repo = git_fixture_env.init_repo(root / "repo", env=env)
        workflows = repo / ".github" / "workflows"
        workflows.mkdir(parents=True)
        content = "on: push\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - run: echo hi\n"
        (workflows / "base.yml").write_text(content)
        outside = root / "outside.yml"
        outside.write_text(content)

        def commit(message):
            argv = ["git", "-C", str(repo), "-c", "user.name=t", "-c", "user.email=t@example.invalid"]
            subprocess.run([*argv, "add", "-A"], env=env, check=True)
            subprocess.run([*argv, "commit", "-qm", message], env=env, check=True)
            return subprocess.check_output([*argv, "rev-parse", "HEAD"], env=env, text=True).strip()

        base = commit("base")
        (workflows / "regular.yaml").write_text(content)
        regular = commit("regular")
        (workflows / "link.yml").symlink_to(outside)
        linked = commit("linked")
        (workflows / "second.yml").symlink_to("base.yml")
        second = commit("second")

        # This exercises the same extraction path on every Python, including
        # versions whose TarFile.extractall has no filter argument.
        with mock.patch.object(gate.tarfile.TarFile, "extractall",
                               side_effect=AssertionError("archive extraction must not run")):
            assert gate.reusable_perms_drift(repo, base, regular) == []
            assert gate.reusable_perms_drift(repo, regular, linked) == [
                "link.yml: workflow archive member is not a regular file"]
            assert gate.reusable_perms_drift(repo, linked, second) == [
                "second.yml: workflow archive member is not a regular file"]


def load_tests(loader, tests, pattern):
    """unittest.main() below runs this file's test_ functions too, each its own case: a direct run judges every one."""
    import unittest
    tests.addTests(unittest.FunctionTestCase(f) for n, f in sorted(globals().items())
                   if n.startswith("test_") and callable(f) and not isinstance(f, type))
    return tests


if __name__ == "__main__":
    import unittest

    unittest.main()
