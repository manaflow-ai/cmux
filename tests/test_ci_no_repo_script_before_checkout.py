#!/usr/bin/env python3
"""No workflow step runs a repository script before the job's first actions/checkout.

On 2026-11-27 cmux-next base tier run 46083543129 went red in "cmux-next generated files (Mac fallback)": its first
step, "Log the Mac fallback", ran `bash scripts/ci/cmux-next-steps/generated-files-linux.sh fallback` before the job
checked the repository out, and a fresh runner workspace has no scripts/ yet (`No such file or directory`, exit 127).
A reused workspace hides this, since the previous job's tree is still there, so it only fails on a clean host.

A step before checkout must be inline shell, or `uses:` an action. This test reads every workflow and refuses a `run:`
before the first checkout that starts with or calls a repository path (scripts/, ./scripts/, tests/, tools/ ...).

A checkout that its `if:` skips does not count. On 2026-12-10 nightly run 48537218588 (nightly-next-one on a self-hosted
signer) ran `bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh` and got exit 127: the job's
"Checkout build ref" is `if: ... runner.environment != 'self-hosted'`, so on that runner the workspace was still the
previous job's tree, which predates the script, and the job's own tree only comes with the warm checkout
(warm-checkout.sh) later. In a job with a warm checkout, a repository path before it needs an earlier root checkout whose
`if:` its own `if:` includes, or an existence test (`[ -f PATH ]`); else it runs from $PUBLISH_TOOLING or inline.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
# A repository path at a command position: line start, after `bash`/`sh`/`python3`/`source`/`.`, or after `&&`/`;`/`|`.
REPO_PATH = re.compile(
    r"(?:^|[;&|]\s*|\b(?:bash|sh|zsh|python3?|source|exec)\s+(?:-\S+\s+)*|^\.\s+)"
    r"(?:\./)?(scripts|tests|tools|cmux-tui|webviews|Packages)/[\w./-]+",
    re.MULTILINE,
)


def is_checkout(step: dict) -> bool:
    return str(step.get("uses", "")).startswith("actions/checkout@")


def is_warm_checkout(step: dict) -> bool:
    return "warm-checkout.sh" in str(step.get("run") or "")


def condition(step: dict) -> str:
    return re.sub(r"\s+", " ", str(step.get("if") or "")).strip()


def stale_workspace_offenders(docs: dict[str, dict]) -> list[str]:
    """Repository paths run before a warm checkout, where no checkout that surely ran put the job's tree in place."""
    found: list[str] = []
    for name, doc in docs.items():
        for job_id, job in (doc.get("jobs") or {}).items():
            steps = [s for s in ((job or {}).get("steps") or []) if isinstance(s, dict)]
            if not any(is_warm_checkout(s) for s in steps):
                continue
            guards: list[str] = []
            for step in steps:
                root = is_checkout(step) and not (step.get("with") or {}).get("path")
                if is_warm_checkout(step) or (root and not condition(step)):
                    break
                if root:
                    guards.append(condition(step))
                    continue
                run = step.get("run")
                if not isinstance(run, str) or not (m := REPO_PATH.search(run)):
                    continue
                if any(g in condition(step) for g in guards) or re.search(r"\[\s+-f\s", run):
                    continue
                label = step.get("name") or run.splitlines()[0]
                found.append(f"{name}: job {job_id}: step {label!r} runs {m.group(0).strip()!r} before the warm checkout, "
                             "on a self-hosted workspace that may be the previous job's tree")
    return found


def offenders() -> list[str]:
    found: list[str] = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        doc = yaml.safe_load(path.read_text()) or {}
        for job_id, job in (doc.get("jobs") or {}).items():
            steps = (job or {}).get("steps") or []
            if not any(is_checkout(s) for s in steps if isinstance(s, dict)):
                continue
            for step in steps:
                if not isinstance(step, dict):
                    continue
                if is_checkout(step):
                    break
                run = step.get("run")
                if isinstance(run, str) and (m := REPO_PATH.search(run)):
                    name = step.get("name") or run.splitlines()[0]
                    found.append(f"{path.name}: job {job_id}: step {name!r} runs {m.group(0).strip()!r} before checkout")
    return found


class NoRepoScriptBeforeCheckout(unittest.TestCase):
    def test_no_step_runs_a_repository_path_before_checkout(self) -> None:
        self.assertEqual(offenders(), [], "move these steps after actions/checkout, or inline them")

    def test_no_step_runs_a_repository_path_before_a_warm_checkout(self) -> None:
        docs = {p.name: yaml.safe_load(p.read_text()) or {} for p in sorted(WORKFLOWS.glob("*.y*ml"))}
        self.assertEqual(stale_workspace_offenders(docs), [],
                         "run these from $PUBLISH_TOOLING, inline them, or move them after the warm checkout")

    def test_the_detector_finds_the_2026_12_10_case(self) -> None:
        job = {"steps": [
            {"name": "Checkout build ref", "if": "runner.environment != 'self-hosted'", "uses": "actions/checkout@v4"},
            {"name": "Checkout publication tooling", "uses": "actions/checkout@v4", "with": {"path": ".publish-tooling"}},
            {"name": "Adopt", "run": "bash scripts/ci/nightly-steps/inline-25-adopt-the-nightly-build-source.sh"},
            {"name": "Claim", "run": "if [ -f scripts/ci/claim.sh ]; then bash scripts/ci/claim.sh; fi"},
            {"name": "Adopt from tooling", "run": 'bash "$PUBLISH_TOOLING/ci/nightly-steps/inline-25.sh"'},
            {"name": "Warm checkout", "run": "bash .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh"},
            {"name": "After", "run": "bash scripts/ci/after.sh"},
        ]}
        found = stale_workspace_offenders({"nightly.yml": {"jobs": {"one": job}}})
        self.assertEqual(len(found), 1, found)
        self.assertIn("inline-25", found[0])

    def test_the_detector_finds_the_2026_11_27_case(self) -> None:
        self.assertTrue(REPO_PATH.search("bash scripts/ci/cmux-next-steps/generated-files-linux.sh fallback"))
        self.assertTrue(REPO_PATH.search("./scripts/select-ci-xcode.sh"))
        self.assertFalse(REPO_PATH.search('echo "CMUX_TEST_REQUIRE_GUI=1" >> "$GITHUB_ENV"'))
        self.assertFalse(REPO_PATH.search('rm -rf "$GITHUB_WORKSPACE/.git"'))


if __name__ == "__main__":
    unittest.main()
