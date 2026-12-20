#!/usr/bin/env python3
"""A job in an environment that only holds secrets logs no deployment on the PR.

Leo (2026-11-07), on a PR timeline: "wow there's so many of these 'temporarily deployed to...'". Every job
that names an environment makes GitHub record a deployment, and the PR shows each one, though these environments
deploy nothing: they scope an App key or a test account. `deployment: false` keeps the secrets and drops the event.
The environments below have no protection rules (`deployment: false` cannot be used with custom deployment
protection rules). A job that mints an OIDC token skips it too: its one consumer, the controller's tree-claim
endpoint (cmuxterm-hq build-fleet/cmd/controller/tree_claim.go), checks the token's repository and workflow_ref,
not its subject. The `artifacts` environment (R2 credentials) records a deployment only from a base branch, whose
publish moves the Cloud and feat channels; a lane branch's commit-addressed upload logs none on its PR.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github/workflows"
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_ENV_CHOICE_RE = re.compile(r"(?:&&|\|\|)\s*'([^']+)'")
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402

SECRETS_ONLY = {
    "ci-attribution-agent",
    "ci-bot",
    "ci-routing-agent",
    "cloud-vm-image-checks",
    "cmux-next-cloud-journey",
    "cmux-next-vm-image-dev",
    "cmux-pr-autofix",
    "ios-streamed-validation",
    "sentry-dsyms",
}

# Declared exceptions to the deployment-false check below, neither in SECRETS_ONLY (their other jobs need not set
# it). release-next is a secrets-only environment (the NEXT feed token) whose admit job sets `deployment: false`
# on purpose (#76932; test_nightly_trusted_routing asserts it). release is the nightly track's other result of
# nightly.yml's decide output; it has only a deployment branch policy, no custom deployment protection rule
# (checked 2026-12-15), so `deployment: false` is valid on shadow-release-publisher.
DEPLOYMENT_FALSE_EXCEPTIONS = {"release", "release-next"}
# nightly.yml's decide job writes this output as 'release-next' (branch nightly-next), 'release', or '' (an RC dry
# run: no environment); a job naming it is in one of the first two.
DECIDED_ENVIRONMENT = "${{ needs.decide.outputs.environment }}"

BASE_ONLY = {"artifacts"}
BASE_ONLY_DEPLOYMENT = ("${{ contains(fromJSON('[\"refs/heads/main\",\"refs/heads/feat-cmux-next\","
                        "\"refs/heads/nightly-next\"]'), github.ref) }}")


def mints_oidc(workflow: dict, job: dict) -> bool:
    permissions = job.get("permissions", workflow.get("permissions")) or {}
    return permissions == "write-all" or (isinstance(permissions, dict) and permissions.get("id-token") == "write")


def records_deployment(workflow: dict, job: object) -> str | None:
    """The secrets-only environment a job enters while still recording a deployment, plain or as a mapping. GitHub
    matches environment names without case, so `CI-Bot` is ci-bot."""
    # workflow_jobs.environment_spec's one shape: None, or {"name": ..., "deployment": ...} as written.
    environment = workflow_jobs.resolve(job).environment if isinstance(job, dict) else None
    name = environment.get("name") if environment is not None else None
    if not isinstance(name, str) or name.casefold() not in SECRETS_ONLY | BASE_ONLY:
        return None
    want = False if name.casefold() in SECRETS_ONLY else BASE_ONLY_DEPLOYMENT
    deployment = environment.get("deployment")
    if deployment == want or (want is not False and narrows_base_only(deployment)):
        return None
    return name


BASE_ONLY_CLAUSE = BASE_ONLY_DEPLOYMENT[len("${{ "):-len(" }}")]


def narrows_base_only(deployment: object) -> bool:
    """`${{ A && <the base-branch clause> }}`: a deployment that records on a base branch only, and only when A
    holds too (a web bundle published for a PR from a base-ref dispatch logs none), is still base-only."""
    if not isinstance(deployment, str) or not (deployment.startswith("${{ ") and deployment.endswith(" }}")):
        return False
    inner = deployment[len("${{ "):-len(" }}")]
    if "||" in inner:
        return False
    return BASE_ONLY_CLAUSE in [part.strip() for part in inner.split("&&")]


def environment_names(name: object) -> list[str]:
    """The environments a name can resolve to: itself, or each quoted result of a `${{ c && 'a' || 'b' }}` choice
    (a literal right after `&&` or `||`; one compared with `==` is an operand, not a result)."""
    if name == DECIDED_ENVIRONMENT:
        return ["release", "release-next"]
    if isinstance(name, str) and name.startswith("${{"):
        return _ENV_CHOICE_RE.findall(name)
    return [name] if isinstance(name, str) else []


def _env_workflows() -> list[tuple[str, dict]]:
    docs: list[tuple[str, dict]] = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        text = path.read_text(encoding="utf-8")
        if "environment" not in text.lower() and "\\" not in text:
            continue
        docs.append((path.name, yaml.load(text, Loader=_YAML_LOADER) or {}))
    return docs


def offenders(docs: list[tuple[str, dict]] | None = None) -> list[str]:
    found = []
    for fname, workflow in (docs if docs is not None else _env_workflows()):
        for name, job in (workflow.get("jobs") or {}).items():
            environment = records_deployment(workflow, job)
            if environment:
                want = "false" if environment.casefold() in SECRETS_ONLY else BASE_ONLY_DEPLOYMENT
                found.append(f"{fname} {name}: environment {environment!r} needs "
                             f"`environment: {{name: ..., deployment: {want}}}`")
    return found


class SecretsOnlyEnvironmentsLogNoDeployment(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.env_docs = _env_workflows()

    def test_every_plain_secrets_only_environment_skips_the_deployment(self) -> None:
        self.assertEqual(offenders(self.env_docs), [])

    def test_deployment_false_is_used_only_where_no_protection_rule_needs_it(self) -> None:
        for fname, workflow in self.env_docs:
            for name, job in (workflow.get("jobs") or {}).items():
                environment = workflow_jobs.resolve(job).environment if isinstance(job, dict) else None
                if environment is not None and environment.get("deployment") is False:
                    names = environment_names(environment.get("name"))
                    self.assertTrue(names, f"{fname} {name}")
                    for each in names:
                        self.assertIn(each, SECRETS_ONLY | DEPLOYMENT_FALSE_EXCEPTIONS, f"{fname} {name}")

    def test_each_form_that_still_records_a_deployment_is_caught(self) -> None:
        self.assertEqual(records_deployment({}, {"environment": "ci-bot"}), "ci-bot")
        self.assertEqual(records_deployment({}, {"environment": {"name": "ci-bot"}}), "ci-bot")
        self.assertIsNone(records_deployment({}, {"environment": {"name": "ci-bot", "deployment": False}}))
        self.assertIsNone(records_deployment({}, {"environment": "release"}))
        self.assertEqual(records_deployment({"permissions": {"id-token": "write"}}, {"environment": "ci-bot"}), "ci-bot")
        self.assertEqual(records_deployment({}, {"environment": "artifacts"}), "artifacts")
        self.assertEqual(records_deployment({}, {"environment": {"name": "artifacts", "deployment": False}}), "artifacts")
        self.assertIsNone(records_deployment({}, {"environment": {"name": "artifacts", "deployment": BASE_ONLY_DEPLOYMENT}}))
        narrowed = "${{ !inputs.pr && " + BASE_ONLY_CLAUSE + " }}"
        self.assertIsNone(records_deployment({}, {"environment": {"name": "artifacts", "deployment": narrowed}}))
        widened = "${{ inputs.pr || " + BASE_ONLY_CLAUSE + " }}"
        self.assertEqual(records_deployment({}, {"environment": {"name": "artifacts", "deployment": widened}}), "artifacts")
        self.assertEqual(records_deployment({}, {"environment": {"name": "artifacts", "deployment": True}}), "artifacts")
        self.assertEqual(environment_names("${{ inputs.f == 'x' && 'ci-bot' || 'release' }}"), ["ci-bot", "release"])
        self.assertEqual(environment_names(DECIDED_ENVIRONMENT), ["release", "release-next"])
        self.assertEqual(environment_names("${{ needs.other.outputs.environment }}"), [])


if __name__ == "__main__":
    sys.exit(unittest.main())
