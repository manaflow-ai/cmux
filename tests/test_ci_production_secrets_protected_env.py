#!/usr/bin/env python3
"""Jobs that hold production secrets run only from protected refs.

A workflow_dispatch run takes the workflow file and the code from whatever
ref the dispatcher picks, so any condition written in the workflow can be
edited away on a branch. GitHub enforces an environment's deployment branch
policy outside the workflow: these jobs declare the `release` environment
(policy: branch main, tags v*), the artifacts environment, or a cloud-vm environment with its own
policy, and their production secrets live in that environment.

The iroh release gate checks out a requested ref; its job with production
Stack credentials also requires that ref to be the run's own revision.
"""

import os
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import workflow_jobs  # noqa: E402
from nightly_workflow_text import nightly_text  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WORKFLOWS = os.path.join(ROOT, ".github", "workflows")
FAILURES = []

# Publishing a commit- or tree-addressed cmux-tui build is not a production
# release: cmux-next builds bundle the daemon of their own cmux-tui tree, and
# helper branches (cmux-tui-pin-*) publish an unmerged branch's tree. Those
# jobs run in the `artifacts` environment (policy: main, feat-cmux-next,
# cmux-tui-pin-*), which holds only the R2 upload credentials.
ARTIFACT_JOBS = {
    "cmux-tui-artifacts.yml": ["publish", "publish-windows", "publish-tree", "publish-tree-tested", "point-feat-channel", "mark-tree-commits"],
}
ARTIFACT_SECRETS = {
    "CF_R2_ACCESS_KEY_ID",
    "CF_R2_SECRET_ACCESS_KEY",
    "CF_R2_ACCOUNT_ID",
    "CMUX_CEF_R2_ACCESS_KEY_ID",
    "CMUX_CEF_R2_SECRET_ACCESS_KEY",
    "CMUX_CEF_R2_ACCOUNT_ID",
}
# mark-tree-commits also signs the Linux release files of commits that share a published tree
# (scripts/ci/cmux-linux-release-aliases.sh, one step): it runs feat-cmux-next's own code only, as the
# point-*-channel jobs that hold the same key do.
# point-feat-channel and publish-tree-tested's feat-cmux-next channel-pointing step sign the acpmux
# channel envelope (cmux-tui/channels/feat-cmux-next.signed.json) with the same Ed25519 + ML-DSA-87 pair;
# every signing step (or its enclosing job) is gated to manaflow-ai/cmux feat-cmux-next/nightly-next.
ARTIFACT_JOB_EXTRA_SECRETS = {
    ("cmux-tui-artifacts.yml", "mark-tree-commits"): {"CMUX_WEB_OTA_SIGNING_KEY", "CMUX_WEB_OTA_PQ_SIGNING_KEY"},
    ("cmux-tui-artifacts.yml", "point-feat-channel"): {"CMUX_WEB_OTA_SIGNING_KEY", "CMUX_WEB_OTA_PQ_SIGNING_KEY"},
    ("cmux-tui-artifacts.yml", "publish-tree-tested"): {"CMUX_WEB_OTA_SIGNING_KEY", "CMUX_WEB_OTA_PQ_SIGNING_KEY"},
    # The attestation's write takes the release App's own API budget, minted in one step gated to feat-cmux-next.
    ("cmux-tui-artifacts.yml", "publish"): {"CMUX_RELEASE_APP_ID", "CMUX_RELEASE_APP_KEY"},
    ("cmux-tui-artifacts.yml", "publish-windows"): {"CMUX_RELEASE_APP_ID", "CMUX_RELEASE_APP_KEY"},
}

NIGHTLY_TRACK_ENVIRONMENT = "${{ needs.decide.outputs.environment }}"
# An RC dry run (rc-dry/**, rc/dry/**) names no environment, so none of its jobs holds a signing or publishing
# secret (#80049; Leo, 2026-12-10: "make sure it's only for the release candiddate and its workflow an making it
# good without actually releasing").
NIGHTLY_TRACK_ENVIRONMENT_RULE = "core.setOutput('environment', isNextRef ? 'release-next' : isRcDryRun ? '' : 'release');"
# cmux-infra's ci-stable copy of decide.cjs (laid over scripts/ci, RFD 0284) writes the same rule as two lines.
NIGHTLY_TRACK_ENVIRONMENT_RULES = (
    NIGHTLY_TRACK_ENVIRONMENT_RULE,
    "if (isRcDryRun) core.setOutput('environment', '');\n"
    "else core.setOutput('environment', isNextRef ? 'release-next' : 'release');",
)
# The jobs after the feed run in the dispatched post-publish run too, where decide skips: the same rule by ref.
NIGHTLY_REF_ENVIRONMENT = "${{ github.ref == 'refs/heads/nightly-next' && 'release-next' || 'release' }}"

RELEASE_JOBS = {
    "release.yml": ["build-sign-notarize"],
    "nightly.yml": ["build-sign-notarize-nightly", "publish-nightly", "publish-nightly-next-github"],
    "ios-app-store.yml": ["upload-and-validate"],
    "ios-testflight.yml": ["set-testflight-notes", "assign-internal-group"],
    "ios-appstore-upload.yml": ["set-testflight-notes", "assign-internal"],
    "repair-nightly-appcast-content-types.yml": ["repair"],
    "update-homebrew.yml": ["update-cask"],
}

# The cmux NEXT feed's own token lives in `release-next` (policy: branch
# nightly-next only).
RELEASE_NEXT_JOBS = {
    "nightly-next-rollback.yml": ["rollback", "pulled-json"],
}


def _check(cond, msg):
    if not cond:
        FAILURES.append(msg)
        print(f"FAIL: {msg}")
    else:
        print(f"ok: {msg}")


def main():
    for name, jobs in RELEASE_JOBS.items():
        document = yaml.load(open(os.path.join(WORKFLOWS, name), encoding="utf-8"), Loader=yaml.BaseLoader)
        for job in jobs:
            definition = document["jobs"].get(job, {})
            # The environment's name as written (workflow_jobs.environment_spec: a string or a mapping's `name`).
            environment = (workflow_jobs.environment_spec(definition) or {}).get("name")
            if name == "nightly.yml" and environment == NIGHTLY_TRACK_ENVIRONMENT:
                # nightly.yml picks the environment per track in `decide`:
                # release-next only for branch nightly-next, release otherwise. decide's
                # github-script lives in scripts/ci/nightly-steps/decide.cjs (#73996), so read
                # the workflow with its moved steps put back inline.
                # Line by line without indent: the inlined module sits under its step's `script: |`.
                nightly_rules = "\n".join(line.strip() for line in nightly_text().splitlines())
                _check(any(rule in nightly_rules for rule in NIGHTLY_TRACK_ENVIRONMENT_RULES),
                       f"{name} {job} environment is release except release-next for nightly-next")
                continue
            if name == "nightly.yml" and environment == NIGHTLY_REF_ENVIRONMENT:
                _check(True, f"{name} {job} environment is release except release-next for nightly-next (by ref)")
                continue
            _check(environment == "release", f"{name} {job} runs in the release environment")
    for name, jobs in RELEASE_NEXT_JOBS.items():
        document = yaml.load(open(os.path.join(WORKFLOWS, name), encoding="utf-8"), Loader=yaml.BaseLoader)
        for job in jobs:
            spec = workflow_jobs.environment_spec(document["jobs"].get(job) or {}) or {}
            _check(spec.get("name") == "release-next",
                   f"{name} {job} runs in the release-next environment")
    for name, jobs in ARTIFACT_JOBS.items():
        text = open(os.path.join(WORKFLOWS, name), encoding="utf-8").read()
        document = yaml.load(text, Loader=yaml.BaseLoader)
        for job in jobs:
            definition = document["jobs"].get(job, {})
            # A mapping keeps the environment and only sets whether it records a deployment.
            _check((workflow_jobs.environment_spec(definition) or {}).get("name") == "artifacts",
                   f"{name} {job} runs in the artifacts environment")
            # Every form GitHub accepts; `secrets: inherit` or a computed index reads ALL_SECRETS, never a subset.
            used = workflow_jobs.secret_names(definition)
            extra = ARTIFACT_JOB_EXTRA_SECRETS.get((name, job), set())
            allowed = ARTIFACT_SECRETS | extra
            _check(used <= allowed, f"{name} {job} uses only R2 upload secrets (found {sorted(used)})")
            if extra:
                job_if = str(definition.get("if") or "")
                job_gated = ("github.repository == 'manaflow-ai/cmux'" in job_if
                             and "refs/heads/feat-cmux-next" in job_if
                             and "pull_request" not in job_if)
                for step in definition.get("steps") or []:
                    if not isinstance(step, dict):
                        continue
                    step_extra = workflow_jobs.secret_names(step) & extra
                    if not step_extra:
                        continue
                    step_if = str(step.get("if") or "")
                    step_gated = ("github.repository == 'manaflow-ai/cmux'" in step_if
                                  and "refs/heads/feat-cmux-next" in step_if
                                  and "pull_request" not in step_if)
                    _check(job_gated or step_gated,
                           f"{name} {job} step {step.get('name')!r} reading {sorted(step_extra)} is gated to feat-cmux-next")
    if FAILURES:
        print(f"\n{len(FAILURES)} failure(s)")
        sys.exit(1)


if __name__ == "__main__":
    main()
