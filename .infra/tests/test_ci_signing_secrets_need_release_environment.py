#!/usr/bin/env python3
"""Every job that reads signing material runs in a protected environment.

Repository-level secrets reach any workflow on any branch a writer can push.
The signing material (Developer ID and iOS distribution certificates,
provisioning profiles, App Store Connect keys, Sparkle EdDSA keys, the
release App credentials, the FFI release App credentials and the
content-signing key) therefore lives only in GitHub
environments whose deployment policy admits the refs that really release:

- `release`: branch main, branches rc/** and tags v*
- `release-next`: branch nightly-next
- `content-signing`: the content-signing key only
- `ffi-release`: branch feat-cmux-next, the FFI release App credentials
  (CMUX_FFI_RELEASE_APP_*) only, read by app-ffi-release.yml's publish and
  repin jobs, app-ffi-repin.yml's repin job, cmux-mobile-ffi-release.yml's
  publish and repin jobs and ios-internal-nightly-trigger.yml's dispatch-only
  yolo job (its stack-branch push). The release App credentials (CMUX_RELEASE_APP_*) never enter it.
- `nightly-next-promote` and `release-surface-ack`: the release App
  credentials (CMUX_RELEASE_APP_*) only, read by nightly.yml's promote guard
  jobs (promote-nightly-next and promote-nightly-next-acked) to move
  nightly-next. No other signing secret enters them.
- `nightly-next-train`: branch feat-cmux-next, the release App credentials
  (CMUX_RELEASE_APP_*) only, read by nightly-next-train.yml's drive job to push
  train commits once NIGHTLY_NEXT_TRAIN is on. No other signing secret enters it.

A job without such an environment would read nothing once the repository-level
copies are deleted, so this guard fails before that breaks a release. It also
refuses workflow-level `env:` that names a signing secret, because that leaks
it into every job of the workflow.

A secret-reading job must also remain a trusted control boundary: it cannot
run a rolling remote installer, and a workflow triggered by a wildcard branch
pattern cannot let that job run on the push. Wildcard push workflows may still
carry a dispatch-only signer when its job condition binds the event and exact
protected ref.
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402

WORKFLOWS = ROOT / ".github/workflows"

RELEASE_ENVIRONMENTS = {"release", "release-next"}
CONTENT_SIGNING_ENVIRONMENTS = {"content-signing"}
FFI_RELEASE_ENVIRONMENTS = {"ffi-release"}
# The only job that may read the FFI release App credentials.
FFI_RELEASE_READERS = {("app-ffi-release.yml", "publish"), ("app-ffi-release.yml", "repin"),
                       ("app-ffi-repin.yml", "repin"),
                       ("cmux-mobile-ffi-release.yml", "publish"), ("cmux-mobile-ffi-release.yml", "repin"),
                       # Dispatch-only: pushes the ios-yolo/ stack branch, whose workflows differ from main's
                       # (GITHUB_TOKEN cannot hold workflows write; run 46080212141).
                       ("ios-internal-nightly-trigger.yml", "yolo")}
PROMOTE_ENVIRONMENTS = {"nightly-next-promote", "release-surface-ack"}
PROMOTE_READERS = {("nightly.yml", "promote-nightly-next"), ("nightly.yml", "promote-nightly-next-acked")}
TRAIN_ENVIRONMENTS = {"nightly-next-train"}
TRAIN_READERS = {("nightly-next-train.yml", "drive")}

SIGNING_SECRET = re.compile(
    r"^(APPLE_[A-Z0-9_]+"
    r"|ASC_API_[A-Z0-9_]+"
    r"|IOS_[A-Z0-9_]+"
    r"|(NIGHTLY_)?SPARKLE_(NEXT_)?PRIVATE_KEY"
    r"|CMUX_RELEASE_APP_[A-Z0-9_]+"
    r"|CMUX_FFI_RELEASE_APP_[A-Z0-9_]+"
    r"|CONTENT_SIGNING_[A-Z0-9_]+)$"
)
QUOTED = re.compile(r"'([^']*)'")
# In `cond && 'a' || 'b'` the results are the literals after && or ||; the
# literals inside the condition ('refs/heads/main') are not environment names.
RESULT_LITERAL = re.compile(r"(?:&&|\|\|)\s*'([^']*)'")
NEEDS_ENVIRONMENT = re.compile(r"^\$\{\{\s*needs\.([A-Za-z0-9_-]+)\.outputs\.environment\s*\}\}$")
SET_ENVIRONMENT = re.compile(r"setOutput\(\s*['\"]environment['\"]\s*,\s*([^;\n]+)\)")
REMOTE_SHELL_INSTALLER = re.compile(r"\bcurl\b[^\n|]*\|\s*(?:ba)?sh\b")
DISPATCH_ONLY = re.compile(r"github\.event_name\s*==\s*['\"]workflow_dispatch['\"]")
EXACT_BRANCH_REF = re.compile(r"github\.ref\s*==\s*['\"]refs/heads/[A-Za-z0-9._/-]+['\"]")
# Round-2 update-1 already owns nightly.yml's rc/** promotion/signing debt.
# Keep this regression focused on newly introduced paths instead of relabeling
# the same known release-surface finding.
WILDCARD_PUSH_EXCEPTIONS = {"nightly.yml"}


def allowed_for(secret: str, reader: tuple[str, str] | None = None) -> set[str]:
    if secret.startswith("CMUX_RELEASE_APP_") and reader in PROMOTE_READERS:
        return RELEASE_ENVIRONMENTS | PROMOTE_ENVIRONMENTS
    if secret.startswith("CMUX_RELEASE_APP_") and reader in TRAIN_READERS:
        return TRAIN_ENVIRONMENTS
    if secret.startswith("CONTENT_SIGNING_"):
        return CONTENT_SIGNING_ENVIRONMENTS
    if secret.startswith("CMUX_FFI_RELEASE_APP_"):
        return FFI_RELEASE_ENVIRONMENTS
    return RELEASE_ENVIRONMENTS


def called_readers_outside_environment(uses: str, secrets: set[str], dynamic: bool) -> list[str] | None:
    """For a job that passes signing secrets to `uses`, each job of the called workflow that reads one of
    them outside that secret's own environment. None when the call cannot be judged (not a local workflow,
    `secrets: inherit` or a computed lookup, or a called job whose environment is not literal)."""
    if dynamic or not uses.startswith("./.github/workflows/"):
        return None
    called = ROOT / uses.removeprefix("./")
    if not called.is_file():
        return None
    document = yaml.safe_load(called.read_text(encoding="utf-8"))
    if not isinstance(document, dict):
        return None
    outside: list[str] = []
    for job_name, job in (document.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        read, read_all = referenced_secrets(job)
        read = read & secrets
        if read_all:
            return None
        if not read:
            continue
        values = environment_values(document, job)
        if values is None:
            return None
        entered = values - {""}
        for secret in sorted(read):
            allowed = allowed_for(secret, (called.name, job_name))
            if not entered or not entered <= allowed:
                outside.append(f"{called.name} {job_name} reads {secret} in {sorted(entered) or 'no environment'}")
    return outside


def forwards_by_name(job: dict, secrets: set[str], dynamic: bool) -> bool:
    """Whether a `uses:` job only forwards signing secrets: no environment of its own, an `if` that binds
    one exact protected ref, each one passed as `NAME: ${{ secrets.NAME }}` and read nowhere else in the
    job, into a local workflow whose every reader of them runs in that secret's own environment."""
    if dynamic or "uses" not in job or not secrets:
        return False
    if workflow_jobs.resolve(job).environment is not None:
        return False
    if not EXACT_BRANCH_REF.search(str(job.get("if", ""))):
        return False
    passed = workflow_jobs.resolve(job).passed_secrets  # {} for `secrets: inherit` or none
    if not passed:
        return False
    for secret in secrets:
        if not re.fullmatch(r"\$\{\{\s*secrets\." + re.escape(secret) + r"\s*\}\}", str(passed.get(secret, "")).strip()):
            return False
    rest = workflow_jobs.copy_job(job, {"secrets": workflow_jobs.DROP})
    if referenced_secrets(rest)[0] & secrets:
        return False
    return called_readers_outside_environment(str(job["uses"]), secrets, dynamic) == []


def referenced_secrets(node: object) -> tuple[set[str], bool]:
    """The signing secrets a node reads (tests/workflow_jobs.py: secrets.X, secrets['X'], any case), and
    whether it can read every secret at once (a computed index, toJSON(secrets), secrets: inherit)."""
    names = workflow_jobs.secret_names(node)
    return {name for name in names if SIGNING_SECRET.match(name)}, workflow_jobs.ALL_SECRETS in names


def environment_values(document: dict, job: dict) -> set[str] | None:
    """The environment names a job can enter, or None when it cannot be resolved."""
    spec = workflow_jobs.resolve(job).environment  # None, or {"name": ..., ...} however it is written
    environment = spec.get("name") if spec is not None else None
    if environment is None:
        return {""}
    environment = str(environment).strip()
    if "${{" not in environment:
        return {environment}
    needs = NEEDS_ENVIRONMENT.match(environment)
    if needs:
        # The value comes from a decision step: read every literal it can set.
        source = (document.get("jobs") or {}).get(needs.group(1))
        if not isinstance(source, dict):
            return None
        values: set[str] = set()
        for step in source.get("steps") or []:
            script = str((step.get("with") or {}).get("script", "")) + str(step.get("run", ""))
            for expression in SET_ENVIRONMENT.findall(script):
                literals = QUOTED.findall(expression)
                if not literals:
                    return None
                values.update(literals)
        return values or None
    # An inline expression: every literal result is a possible value.
    return set(RESULT_LITERAL.findall(environment)) or None


def wildcard_push_branches(document: dict) -> list[str]:
    # PyYAML 1.1 parses the plain key `on` as boolean true.
    triggers = document.get("on", document.get(True, {}))
    if not isinstance(triggers, dict):
        return []
    push = triggers.get("push")
    if not isinstance(push, dict):
        return []
    branches = push.get("branches") or []
    if isinstance(branches, str):
        branches = [branches]
    return [str(branch) for branch in branches if "*" in str(branch)]


def main() -> int:
    failures: list[str] = []
    signing_jobs = 0
    ffi_readers: set[tuple[str, str]] = set()
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        document = yaml.safe_load(path.read_text(encoding="utf-8"))
        if not isinstance(document, dict):
            continue
        wildcard_branches = wildcard_push_branches(document)
        top_level, top_dynamic = referenced_secrets(document.get("env") or {})
        if top_level or top_dynamic:
            failures.append(
                f"{path.name}: workflow-level env names signing secrets {sorted(top_level)}; "
                "move them to the job that runs in the release environment"
            )
        for job_name, job in (document.get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            secrets, dynamic = referenced_secrets(job)
            if not secrets and not dynamic:
                continue
            if dynamic and not secrets:
                # A computed secrets[...] lookup may pick any name, signing included.
                secrets = {"<dynamic secrets[...] lookup>"}
            signing_jobs += 1
            where = f"{path.name} {job_name}"
            if forwards_by_name(job, secrets, dynamic):
                # A caller with no environment that passes each signing secret by its own name, on one exact
                # protected ref, into a local workflow whose every reader runs in that secret's environment.
                # The caller's value is empty (the secret lives only in the environment); GitHub hands the
                # called job its environment's value for a passed name, and "" for one not passed (runs
                # 46247187514, 46298962770). The value exists only inside the called reader, so the caller
                # neither reads it nor needs to be dispatch-only.
                continue
            if any(secret.startswith("CMUX_FFI_RELEASE_APP_") for secret in secrets):
                ffi_readers.add((path.name, job_name))
            scripts = "\n".join(
                str(step.get("run", ""))
                for step in (job.get("steps") or [])
                if isinstance(step, dict)
            )
            if REMOTE_SHELL_INSTALLER.search(scripts):
                failures.append(
                    f"{where}: runs a rolling curl-to-shell installer in a signing-secret job; "
                    "install tools in the credential-free build job or consume a pinned/pre-provisioned tool"
                )
            if wildcard_branches and path.name not in WILDCARD_PUSH_EXCEPTIONS:
                condition = str(job.get("if", ""))
                if not (DISPATCH_ONLY.search(condition) and EXACT_BRANCH_REF.search(condition)):
                    failures.append(
                        f"{where}: reads signing secrets on wildcard push branches {wildcard_branches}; "
                        "the signer must be dispatch-only and bind an exact protected ref"
                    )
            if "uses" in job:
                # A called workflow sees only the secrets its caller passes, so a local one whose every
                # reader of them runs in that secret's own environment is the release boundary itself
                # (ios-internal-nightly.yml review-gate -> ios-review-gate.yml asc-validate, #50706).
                unprotected = called_readers_outside_environment(str(job["uses"]), secrets, dynamic)
                if unprotected is None or unprotected:
                    failures.append(
                        f"{where}: passes signing secrets {sorted(secrets)} into a reusable workflow; "
                        "the called job must read them from its own release environment"
                        + (f" ({'; '.join(unprotected)})" if unprotected else "")
                    )
                continue
            values = environment_values(document, job)
            if values is None:
                failures.append(f"{where}: environment {workflow_jobs.resolve(job).environment!r} cannot be resolved to literal names")
                continue
            entered = values - {""}
            for secret in sorted(secrets):
                allowed = allowed_for(secret, (path.name, job_name))
                if not entered:
                    failures.append(
                        f"{where}: reads {secret} without a protected environment; "
                        f"declare environment: one of {sorted(allowed)}"
                    )
                elif not entered <= allowed:
                    failures.append(
                        f"{where}: reads {secret} in environment {sorted(entered)}; "
                        f"it lives only in {sorted(allowed)}"
                    )
    if ffi_readers != FFI_RELEASE_READERS:
        failures.append(
            f"the FFI release App credentials are read by {sorted(ffi_readers)}; "
            f"only {sorted(FFI_RELEASE_READERS)} may read them"
        )
    if signing_jobs < 5:
        failures.append(f"found only {signing_jobs} signing jobs; this guard is reading the wrong tree")
    if failures:
        print("Signing secrets must be read only inside a protected environment:")
        for failure in failures:
            print(f"  - {failure}")
        return 1
    print(f"OK: {signing_jobs} jobs read signing secrets, each inside a protected environment")
    return 0


if __name__ == "__main__":
    sys.exit(main())
