#!/usr/bin/env python3
"""No workflow step runs a repository script before the job's first actions/checkout.

On 2026-11-27 cmux-next base tier run 46083543129 went red in "cmux-next generated files (Mac fallback)": its first
step, "Log the Mac fallback", ran `bash scripts/ci/cmux-next-steps/generated-files-linux.sh fallback` before the job
checked the repository out, and a fresh runner workspace has no scripts/ yet (`No such file or directory`, exit 127).
A reused workspace hides this, since the previous job's tree is still there, so it only fails on a clean host.

A step before checkout must be inline shell, or `uses:` an action. This test reads every workflow and refuses a `run:`
before the first checkout that starts with or calls a repository path (scripts/, ./scripts/, tests/, tools/ ...).

The step's shell counts too. On 2026-12-09 cmux#78619 set `defaults.run.shell: python3 scripts/ci/overmac-shell.py
{0}` on swift-test, daemon-test and generated-files; their "Give this job its own acpmux home" step ran before checkout
under that shell and failed on a fresh workspace (`can't open file .../scripts/ci/overmac-shell.py`, exit 2), which
held the cmux-next base tier red (fixed by cmux#78675). A `run:` step before the job's last checkout (a step between
the first and a retry checkout runs only when the tree is missing) must name a shell that is not a repository path.
A shell anchored at the workspace (`python3 ${{ github.workspace }}/scripts/ci/overmac-shell.py {0}`, needed because a
relative script resolves against each step's working-directory) is still a repository path and counts the same.

A checkout gated `runner.environment != 'self-hosted'` is skipped on an owned Mac, so it does not end the scan: the
owned Mac's path goes on to its own checkout (an actions/checkout without that gate, or the warm checkout script). On
2026-12-10 cmux#78155 put "Claim the signing slot" (`bash scripts/ci/signing-runner-claim.sh`) right after
such a GitHub-hosted-only checkout in nightly.yml's nightly-next-one; every owned-Mac nightly-next then failed there
with exit 127 (runs 48451980253 and 48460581581) and no nightly published. A run that first tests the same path with
`[ -f PATH ]` (cmux#79019's fix) is not flagged.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_REPO_BARE_RE = re.compile(r"(?:\./)?(?:scripts|tests|tools|cmux-tui|webviews|Packages)/[\w./-]+")
# A repository path at a command position: line start, after `bash`/`sh`/`python3`/`source`/`.`, or after `&&`/`;`/`|`.
REPO_PATH = re.compile(
    r"(?:^|[;&|]\s*|\b(?:bash|sh|zsh|python3?|source|exec)\s+(?:-\S+\s+)*|^\.\s+)"
    r"(?:\./)?(scripts|tests|tools|cmux-tui|webviews|Packages)/[\w./-]+",
    re.MULTILINE,
)
# The same path anchored at the workspace, as a job's default shell names it.
WORKSPACE_PATH = re.compile(
    r"(?:\$\{\{\s*github\.workspace\s*\}\}|\$\{?GITHUB_WORKSPACE\}?)/"
    r"(?:\./)?(scripts|tests|tools|cmux-tui|webviews|Packages)/[\w./-]+"
)

# A step gated to GitHub-hosted runners: an owned (self-hosted) Mac skips it.
HOSTED_ONLY = re.compile(r"runner\.environment\s*!=\s*'self-hosted'")
# The owned Mac's own checkout of the workspace tree when actions/checkout is GitHub-hosted only.
WARM_CHECKOUT = re.compile(r"warm-checkout\.sh")


def is_checkout(step: dict) -> bool:
    return str(step.get("uses", "")).startswith("actions/checkout@")


def hosted_only(step: dict) -> bool:
    return bool(HOSTED_ONLY.search(str(step.get("if", ""))))


def is_owned_checkout(step: dict) -> bool:
    """A step that leaves the workspace tree in place on an owned Mac."""
    if hosted_only(step):
        return False
    return is_checkout(step) or bool(WARM_CHECKOUT.search(str(step.get("run") or "")))


def tests_for_itself(run: str, m: re.Match) -> bool:
    """The step runs the path only after `[ -f PATH ]` (or `test -f PATH`) said it is there: #79019's claim."""
    path = _REPO_BARE_RE.search(m.group(0)).group(0)
    bare = re.escape(path.removeprefix("./"))
    return bool(re.search(r"(?:\[|\btest)\s+-f\s+[\"']?(?:\./)?" + bare + r"\b", run[:m.end()]))


def scan(where: str, steps: list) -> list[str]:
    found: list[str] = []
    owned_only = False  # past a GitHub-hosted-only checkout: only an owned Mac is still without the tree
    for step in steps:
        if not isinstance(step, dict):
            continue
        if owned_only:
            if is_owned_checkout(step):
                break
            if hosted_only(step):
                continue
        elif is_checkout(step):
            if not hosted_only(step):
                break
            owned_only = True
            continue
        run = step.get("run")
        if isinstance(run, str) and (m := REPO_PATH.search(run)) and not tests_for_itself(run, m):
            name = step.get("name") or run.splitlines()[0]
            on = " on an owned Mac (the checkout before it is GitHub-hosted only)" if owned_only else ""
            found.append(f"{where}: step {name!r} runs {m.group(0).strip()!r} before checkout{on}")
    return found


def checkout_span(steps: list) -> int:
    """Index of the job's last actions/checkout step: every step before it can run without the tree."""
    last = -1
    for index, step in enumerate(steps):
        if isinstance(step, dict) and is_checkout(step):
            last = index
    return last


def _checkout_workflows() -> list[tuple[str, dict]]:
    docs: list[tuple[str, dict]] = []
    for path in sorted(WORKFLOWS.glob("*.y*ml")):
        text = path.read_text(encoding="utf-8")
        if "checkout" not in text.lower() and "\\" not in text:
            continue
        docs.append((path.name, yaml.load(text, Loader=_YAML_LOADER) or {}))
    return docs


def shell_offenders(docs: list[tuple[str, dict]] | None = None) -> list[str]:
    found: list[str] = []
    for fname, doc in (docs if docs is not None else _checkout_workflows()):
        workflow_shell = ((doc.get("defaults") or {}).get("run") or {}).get("shell")
        for job_id, job in (doc.get("jobs") or {}).items():
            job = job or {}
            steps = job.get("steps") or []
            job_shell = ((job.get("defaults") or {}).get("run") or {}).get("shell") or workflow_shell
            for step in steps[: max(checkout_span(steps), 0)]:
                if not isinstance(step, dict) or "run" not in step:
                    continue
                shell = str(step.get("shell") or job_shell or "")
                if m := REPO_PATH.search(shell) or WORKSPACE_PATH.search(shell):
                    name = step.get("name") or str(step["run"]).splitlines()[0]
                    found.append(f"{fname}: job {job_id}: step {name!r} runs under shell {m.group(0).strip()!r} before checkout")
    return found


def offenders(docs: list[tuple[str, dict]] | None = None) -> list[str]:
    found: list[str] = []
    for fname, doc in (docs if docs is not None else _checkout_workflows()):
        for job_id, job in (doc.get("jobs") or {}).items():
            steps = (job or {}).get("steps") or []
            if not any(is_checkout(s) for s in steps if isinstance(s, dict)):
                continue
            found += scan(f"{fname}: job {job_id}", steps)
    return found


class NoRepoScriptBeforeCheckout(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.checkout_docs = _checkout_workflows()

    def test_no_step_runs_a_repository_path_before_checkout(self) -> None:
        self.assertEqual(offenders(self.checkout_docs), [], "move these steps after actions/checkout, or inline them")

    def test_no_step_before_checkout_runs_under_a_repository_shell(self) -> None:
        self.assertEqual(shell_offenders(self.checkout_docs), [], "give these steps `shell: bash`")

    def test_the_detector_finds_the_2026_12_09_case(self) -> None:
        self.assertTrue(REPO_PATH.search("python3 scripts/ci/overmac-shell.py {0}"))
        self.assertFalse(REPO_PATH.search("bash --noprofile --norc -eo pipefail {0}"))
        self.assertTrue(WORKSPACE_PATH.search("python3 ${{ github.workspace }}/scripts/ci/overmac-shell.py {0}"))
        self.assertFalse(WORKSPACE_PATH.search('rm -rf "$GITHUB_WORKSPACE/.git"'))

    def test_the_detector_finds_the_2026_11_27_case(self) -> None:
        self.assertTrue(REPO_PATH.search("bash scripts/ci/cmux-next-steps/generated-files-linux.sh fallback"))
        self.assertTrue(REPO_PATH.search("./scripts/select-ci-xcode.sh"))
        self.assertFalse(REPO_PATH.search('echo "CMUX_TEST_REQUIRE_GUI=1" >> "$GITHUB_ENV"'))
        self.assertFalse(REPO_PATH.search('rm -rf "$GITHUB_WORKSPACE/.git"'))


    def test_a_github_hosted_only_checkout_does_not_cover_an_owned_mac(self) -> None:
        # The 2026-12-10 #78155 order: the checkout is skipped on an owned Mac, then the claim runs a repo script.
        hosted = {"uses": "actions/checkout@v4", "if": "inputs.x == '' && runner.environment != 'self-hosted'"}
        claim = {"name": "Claim the signing slot", "run": "bash scripts/ci/signing-runner-claim.sh"}
        warm = {"name": "Checkout build ref (warm)", "if": "runner.environment == 'self-hosted'",
                "run": "bash .publish-tooling/scripts/ci/nightly-steps/warm-checkout.sh"}
        later = {"name": "Select Xcode", "run": "./scripts/select-ci-xcode.sh"}
        self.assertEqual(scan("j", [hosted, claim, warm, later]),
                         ["j: step 'Claim the signing slot' runs 'bash scripts/ci/signing-runner-claim.sh' "
                          "before checkout on an owned Mac (the checkout before it is GitHub-hosted only)"])
        self.assertEqual(scan("j", [hosted, warm, later]), [])
        self.assertEqual(scan("j", [{"uses": "actions/checkout@v4"}, claim]), [])
        self.assertEqual(scan("j", [hosted, {**claim, "if": "runner.environment != 'self-hosted'"}, warm]), [])
        # #79019's fix (merged): the claim runs the script only when the workspace has it.
        guarded = {"name": claim["name"], "run": "if [ -f scripts/ci/signing-runner-claim.sh ]; then "
                   "bash scripts/ci/signing-runner-claim.sh\nelse echo no checkout yet; fi"}
        self.assertEqual(scan("j", [hosted, guarded, warm]), [])
        # A guard on another file does not cover the script.
        self.assertEqual(len(scan("j", [hosted, {**guarded, "run": guarded["run"].replace("[ -f scripts/ci/signing-runner-claim.sh ]", "[ -f README.md ]")}, warm])), 1)
        # Another allowed shape: a step places the script under .nightly-signing-control/ (the workspace copy, else
        # the workflow commit's, fetched), and the claim runs that copy.
        place = {"name": "Place the claim script at the workflow commit",
                 "run": 'd=scripts/ci; s="$d/signing-runner-claim.sh"\nmkdir -p ".nightly-signing-control/$d"\n'
                        'if [ -f "$s" ]; then cp "$s" ".nightly-signing-control/$s"; '
                        'else curl -fsSL -o ".nightly-signing-control/$s" "https://x/$s"; fi'}
        placed = {"name": claim["name"], "run": "bash .nightly-signing-control/scripts/ci/signing-runner-claim.sh"}
        self.assertEqual(scan("j", [hosted, place, placed, warm]), [])



if __name__ == "__main__":
    unittest.main()
