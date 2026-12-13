#!/usr/bin/env python3
"""Supply-chain trust boundaries for workflows, images, and vendored source."""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402


ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
SHA256_IMAGE = re.compile(r"^[^@\s]+@sha256:[0-9a-f]{64}$")


# The Blacksmith outage failover reads a variable but only ever picks another
# Blacksmith Linux size (an ephemeral VM, never a persistent runner).
OVERFLOW_FAILOVER = re.compile(r"vars\.CI_CLOUD_OVERFLOW_SAVED && fromJSON\(vars\.RUNNER_POOLS\)\.linux(?:_\d+)? \|\| "
    # A fork pull request's branch of the one Linux label (scripts/ci/one_linux_label.py): fork runs only.
    r"|github\.event\.pull_request\.head\.repo\.full_name != github\.repository && 'ubuntu-[^']+'"
    # The Linux overflow switch (#75392): another Linux label for the same runner, never a persistent one.
    r"|vars\.CI_OVERFLOW_LINUX \|\| ")

def workflow(name: str) -> dict:
    return yaml.load((WORKFLOWS / name).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)


def environment_name(job: dict) -> object:
    """A job's environment name, whether it is written plain or as {name, deployment: false}."""
    return (workflow_jobs.resolve(job).environment or {}).get("name")


def runs_on_text(job: dict) -> str:
    """Every runs-on a job's matrix cells write, one per line; a matrix nothing resolves fails."""
    cells = workflow_jobs.runs_on_cells(job)
    assert cells is not None, f"runs-on reads a matrix value nothing resolves: {job.get('name')}"
    return "\n".join(cells)


def run_text(job: dict) -> str:
    return "\n".join(str(step.get("run", "")) for step in job.get("steps", []))


def test_secret_dispatch_jobs_use_branch_restricted_environments_and_ephemeral_runners() -> None:
    cases = (
        (
            "build-ghosttykit.yml",
            "build-ghosttykit",
            "ghostty-release",
            "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || fromJSON(vars.RUNNER_POOLS).macos_15 }}",
        ),
        (
            "ios-streamed-validate.yml",
            "validate",
            "ios-streamed-validation",
            "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || fromJSON(vars.RUNNER_POOLS).macos_26 }}",
        ),
    )
    for name, job_name, environment, runner in cases:
        job = workflow(name)["jobs"][job_name]
        assert environment_name(job) == environment, f"{name} secrets need {environment}"
        assert workflow_jobs.runs_on_cells(job) == [runner], f"{name} must use its declared ephemeral pool"
        assert "fromJSON(vars.RUNNER_POOLS)." in runner

    shared_secret_readers = (
        ("ci-compile-attribution.yml", "fix", "ci-attribution-agent"),
    )
    for name, job_name, environment in shared_secret_readers:
        job = workflow(name)["jobs"][job_name]
        assert environment_name(job) == environment, f"{name} secrets need {environment}"


def test_pull_request_target_jobs_never_receive_oidc() -> None:
    checked = 0
    for path in sorted(WORKFLOWS.glob("*.yml")):
        document = yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        triggers = document.get("on") or {}
        if "pull_request_target" not in triggers:
            continue
        checked += 1
        top_permissions = document.get("permissions") or {}
        assert top_permissions.get("id-token") != "write", f"{path.name} grants workflow-level OIDC"
        for job_name, job in (document.get("jobs") or {}).items():
            permissions = job.get("permissions") or {}
            assert permissions.get("id-token") != "write", f"{path.name} {job_name} grants OIDC"
    assert checked >= 1, "no pull_request_target workflows were inspected"


def test_dispatchable_jobs_with_external_credentials_use_environments() -> None:
    checked = 0
    for path in sorted(WORKFLOWS.glob("*.yml")):
        document = yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
        if "workflow_dispatch" not in (document.get("on") or {}):
            continue
        for job_name, job in (document.get("jobs") or {}).items():
            names = workflow_jobs.secret_names(job) - {"GITHUB_TOKEN"}
            inherited = workflow_jobs.resolve(job).inherits_secrets
            if not names and not inherited:
                continue
            checked += 1
            assert not inherited, f"{path.name} {job_name} inherits every caller secret"
            uses = job.get("uses") or ""
            if uses.startswith("./.github/workflows/"):
                # A caller job cannot name an environment; the jobs of the called workflow that read the
                # passed secrets must, so the environment's branch policy still bounds who gets them. A
                # called job that is itself a caller passes them on: its callee's jobs must, and so on.
                pending, seen = [uses], set()
                while pending:
                    called = pending.pop()
                    if called in seen:
                        continue
                    seen.add(called)
                    callee = yaml.load((ROOT / called[2:]).read_text(encoding="utf-8"), Loader=yaml.BaseLoader)
                    for callee_name, callee_job in (callee.get("jobs") or {}).items():
                        if not workflow_jobs.secret_names(callee_job) - {"GITHUB_TOKEN"}:
                            continue
                        nested = callee_job.get("uses") or ""
                        if nested.startswith("./.github/workflows/"):
                            pending.append(nested)
                            continue
                        assert workflow_jobs.resolve(callee_job).environment, (
                            f"{path.name} {job_name} passes secrets to {called} {callee_name}, which has no environment"
                        )
                continue
            assert workflow_jobs.resolve(job).environment, (
                f"{path.name} {job_name} can receive external credentials without an environment"
            )
    assert checked >= 50, "dispatchable credential consumers were not comprehensively inspected"

    # ci-macos.yml admission-placement and late-placement left with cmux#75170 (RFD 0106 steps 8-9).
    secretless_pr_jobs = (
        ("ci.yml", "changes", "ci-routing-agent", True),
        ("ci-macos.yml", "macos-compile-admission", "ci-build-cache-reader", True),
        ("cmux-next.yml", "macos-placement", "ci-routing-agent", False),
        ("cmux-next.yml", "release-compile", "ci-build-cache-reader", False),
        ("test-ios.yml", "runner", "ci-routing-agent", True),
    )
    for name, job_name, trusted_environment, has_merge_group in secretless_pr_jobs:
        environment = environment_name(workflow(name)["jobs"][job_name]) or ""
        assert trusted_environment in environment
        assert "pull_request" in environment and f"'{trusted_environment}' || ''" in environment, (
            f"{name} {job_name} exposes an environment credential to PR code"
        )
        if has_merge_group:
            assert "merge_group" in environment


def test_cloud_dogfood_keeps_the_public_installer_out_of_the_secret_job() -> None:
    dogfood = workflow("cloud-vm-dogfood.yml")
    jobs = dogfood["jobs"]
    smoke = jobs["public-installer-smoke"]
    installer = jobs["installer"]
    journey = jobs["journey"]

    assert workflow_jobs.resolve(smoke).environment is None
    assert not workflow_jobs.secret_names(smoke)
    assert not re.search(r"vars\.(?!RUNNER_POOLS)", OVERFLOW_FAILOVER.sub("", runs_on_text(smoke)))
    assert "https://cmux.com/tui/install.sh" in run_text(smoke)
    assert "CMUX_TUI_INSTALL_MS" in run_text(smoke)
    assert any("actions/upload-artifact@" in str(step.get("uses", "")) for step in smoke["steps"])

    assert workflow_jobs.resolve(installer).environment is None
    # cmux#78543 (RFD 0284) adds the overlay job every scripts/ci reader needs; the installer still waits for the public smoke.
    # Or the installer lays ci-stable itself (.github/actions/ci-infra-lay) and waits for the public smoke alone.
    assert sorted(set(installer.get("needs") or []) - {"ci-infra-overlay"}) == ["public-installer-smoke"]
    assert (installer.get("permissions") or {}).get("attestations") == "read"
    assert not workflow_jobs.secret_names(installer)
    assert not re.search(r"vars\.(?!RUNNER_POOLS)", OVERFLOW_FAILOVER.sub("", runs_on_text(installer)))
    installer_script = run_text(installer)
    # #56977 wraps gh in gh_waiting_out_rate_limit (a bounded 403 back-off); the verify itself stays required.
    assert re.search(r"\bgh(_waiting_out_rate_limit)? attestation verify\b", installer_script)
    assert "--source-ref refs/heads/main" in installer_script
    assert "sourceRepositoryDigest" in installer_script
    assert "latest/manifest.json" not in installer_script
    assert "$RUNNER_TEMP/public-cmux/cmux" in installer_script
    assert 'cmux-tui/$commit/$artifact' not in installer_script
    assert any("actions/download-artifact@" in str(step.get("uses", "")) for step in installer["steps"])
    assert any("actions/upload-artifact@" in str(step.get("uses", "")) for step in installer["steps"])

    assert journey.get("needs") == "installer"
    # NEXT Cloud: the cmux VM API's own environments, never classic cloud-vm-*. #59050 (Leo) signs paused staging
    # reads in from cmux-next-vm-image-dev; every branch of the expression is still a named, gated environment.
    assert workflow_jobs.resolve(journey).environment == {
        "name": "${{ inputs.paused_reads && inputs.target == 'staging' && 'cmux-next-vm-image-dev'"
        " || format('cmux-vm-{0}', inputs.target) }}"
    }
    assert "/api/vm" not in yaml.dump(journey)
    assert "scripts/cmux-next/cloud-vm-dogfood-journey.ts" in run_text(journey)
    assert not re.search(r"vars\.(?!RUNNER_POOLS)", OVERFLOW_FAILOVER.sub("", runs_on_text(journey)))
    assert "STACK_SECRET_SERVER_KEY" not in yaml.dump(journey)
    assert "CMUX_VM_SMOKE_API_KEY" not in workflow_jobs.effective_env(dogfood, journey)
    assert any("actions/download-artifact@" in str(step.get("uses", "")) for step in journey["steps"])
    assert "CMUX_TUI_INSTALL_MS" in run_text(journey)
    secret_steps = [
        step for step in journey["steps"]
        if any(workflow_jobs.secret_names(value) and "!= ''" not in str(value) for value in (step.get("env") or {}).values())
    ]
    assert len(secret_steps) == 1
    assert secret_steps[0].get("name") == "Journey"


def test_cloud_dogfood_cli_passes_the_selected_team_scope() -> None:
    journey = (ROOT / "scripts/cmux-next/cloud-vm-dogfood-journey.ts").read_text()
    assert 'const cliTeam = sessionAuth?.team ?? (useService ? serviceTeam : "");' in journey
    assert 'CMUX_VM_TEAM_ID: cliTeam' in journey


def test_environment_secret_rollout_keeps_untrusted_jobs_secretless() -> None:
    image_promote = workflow("cloud-vm-image-promote.yml")
    assert set(image_promote["on"]) == {"workflow_dispatch"}
    assert image_promote.get("permissions") == {"contents": "read", "actions": "read"}
    # production promotes in its own environment; dev keeps the dev one. The gate job that runs
    # first for production names no environment (a job naming a missing one would create it).
    assert workflow_jobs.resolve(image_promote["jobs"]["promote"]).environment == {
        "name": "${{ inputs.channel == 'production' && 'cmux-next-vm-image-prod' || 'cmux-next-vm-image-dev' }}"
    }
    assert workflow_jobs.resolve(image_promote["jobs"]["prod-gate"]).environment is None
    image_bake = workflow("cloud-vm-image-bake.yml")
    assert image_bake.get("permissions") == {"contents": "read"}
    assert workflow_jobs.resolve(image_bake["jobs"]["bake"]).environment == {
        "name": "${{ inputs.mode == 'prod-copy' && 'cmux-next-vm-image-prod' || 'cmux-next-vm-image-dev' }}"
    }
    assert workflow_jobs.resolve(image_bake["jobs"]["prod-gate"]).environment is None

    backend_jobs = workflow("backend.yml")["jobs"]
    for job_name in ("migrations-development", "preview", "preview-cleanup"):
        assert "vars.CMUX_NEXT_PREVIEW_BROKER_ENABLED == '1'" in backend_jobs[job_name].get("if", ""), (
            f"backend {job_name} must skip before its protected environment is evaluated"
        )

    docs_deploy = workflow("docs-deploy-reusable.yml")["jobs"]["deploy"]
    assert workflow_jobs.resolve(docs_deploy).environment == {"name": "docs-${{ inputs.channel }}"}
    docs_run = run_text(docs_deploy)
    for secret in ("VERCEL_ORG_ID", "VERCEL_PROJECT_ID", "VERCEL_TOKEN"):
        assert secret in yaml.dump(docs_deploy)
    assert "secrets.vercel_" not in yaml.dump(docs_deploy)

    pr_autofix = workflow("cmux-next-pr-autofix.yml")["jobs"]["push"]
    assert workflow_jobs.resolve(pr_autofix).environment == {"name": "cmux-pr-autofix", "deployment": "false"}
    assert "github.event_name != 'pull_request'" in pr_autofix.get("if", ""), (
        "the protected App job must skip PR refs before environment evaluation"
    )


def test_ci_and_deployment_container_images_are_digest_pinned() -> None:
    workflow_images = (
        ("backend.yml", "test", "postgres"),
        ("backend.yml", "test", "mysql"),
        ("release-rails.yml", "rails", "postgres"),
        ("web-validation.yml", "database", "postgres"),
        ("ci-web.yml", "web-db-migrations", "postgres"),
    )
    for name, job_name, service in workflow_images:
        image = workflow(name)["jobs"][job_name]["services"][service]["image"]
        assert SHA256_IMAGE.fullmatch(image), f"{name} {job_name}/{service} is mutable: {image}"

    dockerfile = ROOT / "backend/chief-opencode/image/Dockerfile"
    bases = [
        line.split(maxsplit=1)[1].split()[0]
        for line in dockerfile.read_text(encoding="utf-8").splitlines()
        if line.startswith("FROM ")
    ]
    assert len(bases) == 2
    for image in bases:
        assert SHA256_IMAGE.fullmatch(image), f"{dockerfile}: mutable base {image}"


def test_vendored_stack_auth_records_origin_patch_and_license_status() -> None:
    provenance = ROOT / "vendor/stack-auth-swift-sdk-prerelease/README.cmux.md"
    text = provenance.read_text(encoding="utf-8")
    assert "https://github.com/stack-auth/swift-sdk-prerelease" in text
    assert "784d147c4c0510c33f591d13b7a1142bbf094c65" in text
    assert "No upstream license file" in text
    for changed in (
        "Sources/StackAuth/APIClient.swift",
        "Sources/StackAuth/Models/User.swift",
        "Sources/StackAuth/StackClientApp.swift",
        "Tests/StackAuthTests/OAuthTests.swift",
        "Tests/StackAuthTests/TestConfig.swift",
    ):
        assert f"`{changed}`" in text


def test_ios_archives_hold_no_secret_and_the_signer_holds_sentry() -> None:
    """The iOS archive jobs build a dispatched sha's code on a shared Mac with no environment: no secret reaches them.

    Base run 48436483849 (2026-12-10): ios-cmux-testflight.yml's archive (and INTERNAL's, its twin) read the Sentry DSN
    and auth token. The signer, behind the release environment, stamps the DSN and uploads the dSYMs instead.
    """
    for name in ("ios-cmux-testflight.yml", "ios-internal-nightly.yml", "ios-beta-testflight.yml"):
        jobs = workflow(name)["jobs"]
        archive = jobs["archive"]
        assert not workflow_jobs.resolve(archive).environment, f"{name} archive must not name an environment"
        assert "secrets." not in str(archive), f"{name} archive builds a dispatched sha's code and holds no secret"
    for name in ("ios-cmux-testflight.yml", "ios-internal-nightly.yml"):
        upload = workflow(name)["jobs"]["upload"]
        assert environment_name(upload) == "release", f"{name} signer holds the release environment"
        assert {"CMUX_IOS_SENTRY_DSN", "CMUX_IOS_SENTRY_AUTH_TOKEN"} <= workflow_jobs.secret_names(upload), (
            f"{name} signer stamps the Sentry DSN and uploads the dSYMs"
        )


if __name__ == "__main__":
    test_secret_dispatch_jobs_use_branch_restricted_environments_and_ephemeral_runners()
    test_pull_request_target_jobs_never_receive_oidc()
    test_dispatchable_jobs_with_external_credentials_use_environments()
    test_ios_archives_hold_no_secret_and_the_signer_holds_sentry()
    test_cloud_dogfood_keeps_the_public_installer_out_of_the_secret_job()
    test_environment_secret_rollout_keeps_untrusted_jobs_secretless()
    test_ci_and_deployment_container_images_are_digest_pinned()
    test_vendored_stack_auth_records_origin_patch_and_license_status()
    print("supply-chain security checks passed")
