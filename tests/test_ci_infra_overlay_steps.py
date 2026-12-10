#!/usr/bin/env python3
"""Every job that reads scripts/ci after a cmux checkout lays cmux-infra's scripts/ci at ci-stable over it first
(RFD 0284 step 2, artifact form).

Leo, 2026-12-09: "78234 is just too big. it conflicts. we need to just not need to do this", and earlier "man ok i
want us to not need ot rely on this tho" (the pin bump). Each workflow's one ci-infra-overlay job calls
ci-infra-overlay.yml, the only place that holds CI_INFRA_DEPLOY_KEY (a read-only deploy key: no expiry): it fetches cmux-infra's cmux/scripts/ci at
ci-stable (or the full sha vars.CI_INFRA_PIN) and uploads it as a one-day artifact; each reading job downloads it with
the run's own runtime token ("Lay ci-stable scripts/ci"), so an infra fix reaches cmux CI with no cmux PR. Design:
cmuxterm-hq docs/design/cmux-ci-live-infra-ref.md.

This guard refuses:
- a job that reads scripts/ci (or a CI guard test cmux-infra owns) after a cmux checkout with no lay step before it
  (a new job, or one the codemod missed): run cmux-infra `cmux/artifact_overlay_steps.py CMUX_ROOT`;
- a lay step in a job that does not need ci-infra-overlay, directly or through its needs (outside a workflow only
  ever called): it could run before the upload;
- an overlay job that is not a bare call of ci-infra-overlay.yml, or a fetch there whose ref a pull request could
  pick: only ci-stable or vars.CI_INFRA_PIN. The one condition it may carry is the same-repository gate
  (SAME_REPOSITORY_GATE, tests/test_ci_fork_runner_routing.py): it can only keep a fork's pull_request_target run from
  starting the overlay, never pick a ref or a runner;
- CI_INFRA_DEPLOY_KEY (or the retired CI_INFRA_READ_TOKEN) in any job but ci-infra-overlay, or in a workflow but
  ci-infra-overlay.yml and the owned overlay it alone calls (OWNED, workflow_call only, every job same-repo-gated).

The coordinators' call (2026-12-10) on outsider-triggered workflows: "A workflow that has to reach our pools gets
split: an untrusted hosted job does the outsider-facing part, and a trusted job gated on an insider or approval label
does the rest. No allowlist entries or exemptions in the guard." The gate and OWNED are that split's two halves.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci" / "_vendor"))
import yaml  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"
GUARD = "[deterministic guard]"
JOB = "ci-infra-overlay"
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
REUSABLE = "ci-infra-overlay.yml"
# The owned half of the overlay: the fetches on our pools, which ci-infra-overlay.yml alone calls, behind the gate.
OWNED = "ci-infra-overlay-owned.yml"
SAME_REPOSITORY_GATE = ("github.event_name != 'pull_request_target' || "
                        "github.event.pull_request.head.repo.full_name == github.repository")
TREE_RE = re.compile(r"actions/checkout@|\*a-checkout|mirror-checkout|unpack\.sh unpack|git checkout FETCH_HEAD --|/var/lib/cmux-git/cmux\.git|steps\.checkout\.outcome == 'failure'")
# The language-boundaries check runs the base's own copy by design, and a change to its workflow is Leo's call
# (.github/language-boundaries.toml). update-homebrew checks out only manaflow-ai/homebrew-cmux. nightly.yml runs
# its own per-job ci-stable step (cmux#78289, fail-closed since cmux#78503), whose jobs already hold release secrets.
# nightly-sign.yml's shadow jobs name no secret in any form (tests/test_nightly_sign_shadow_workflow.py), and every
# secret-reading step of app-ffi-release.yml runs only on the release ref (tests/test_ci_release_publish_tag_gate.py):
# both run cmux's own copy until RFD 0284 Pass B gives them a route that holds no token there.
EXEMPT = {"language-boundaries.yml", "update-homebrew.yml", "nightly.yml", "nightly-sign.yml", "app-ffi-release.yml"}
# cmux-tui-artifacts.yml keep-feat-channel must start before the publisher ends, with no needs
# (tests/test_cmux_tui_dispatch_points_channel.py, a file cmux-infra owns): it runs cmux's own copy until that test,
# changed in cmux-infra, reaches cmux.
EXEMPT_JOBS = {("cmux-tui-artifacts.yml", "keep-feat-channel")}


def readers() -> set[str]:
    manifest = ROOT / ".github" / "ci-infra.manifest"
    tests = set()
    if manifest.exists():
        tests = {line.split()[1] for line in manifest.read_text().splitlines()
                 if line.strip() and not line.startswith("#") and line.split()[1].startswith("tests/")}
    return {"scripts/ci"} | tests


def only_called(doc: dict) -> bool:
    on = doc.get("on", doc.get(True)) or {}
    if not isinstance(on, dict) or "workflow_call" not in on:
        return False
    call = on.get("workflow_call") or {}
    return len(on) == 1 or bool(isinstance(call, dict) and call.get("secrets"))


def cmux_tree(step: dict) -> bool:
    text = str(step)
    repo = str((step.get("with") or {}).get("repository", "")) if isinstance(step.get("with"), dict) else ""
    return bool(TREE_RE.search(text)) and repo in ("", "manaflow-ai/cmux", "${{ github.repository }}")


def findings(name: str, text: str, reads: set[str]) -> list[str]:
    doc = yaml.safe_load(text)
    called = only_called(doc)
    out = []
    jobs = {k: j for k, j in (doc.get("jobs") or {}).items() if isinstance(j, dict)}

    def upstream(job_name: str) -> set[str]:
        seen, todo = set(), [job_name]
        while todo:
            needs = jobs.get(todo.pop(), {}).get("needs") or []
            for n in [needs] if isinstance(needs, str) else needs:
                if n not in seen:
                    seen.add(n)
                    todo.append(n)
        return seen

    for job_name, job in jobs.items():
        dumped = str(job)
        for secret in ("CI_INFRA_DEPLOY_KEY", "CI_INFRA_READ_TOKEN"):
            if secret in dumped and job_name != JOB:
                out.append(f"{name}:{job_name} holds {secret} (only {JOB} may)")
        if (name, job_name) in EXEMPT_JOBS:
            continue
        if job_name == JOB:
            if job.get("uses") != f"./.github/workflows/{REUSABLE}" or set(job) - {"uses", "with", "secrets", "if"}:
                out.append(f"{name}:{JOB} is not a bare call of {REUSABLE}")
            elif "if" in job and SAME_REPOSITORY_GATE not in str(job["if"]):
                out.append(f"{name}:{JOB} carries a condition other than the same-repository gate")
            continue
        if f"./.github/workflows/{OWNED}" in dumped:
            out.append(f"{name}:{job_name} calls {OWNED} (only {REUSABLE} may)")
        tree, laid = False, False
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            if step.get("name") == LAY:
                laid = True
                if not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            if cmux_tree(step):
                tree, laid = True, False
                continue
            if tree and not laid and any(r in str(step) for r in reads):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} with no lay step since "
                           "its last checkout")
                break
    return out


def owned_findings(text: str) -> list[str]:
    """The owned overlay: called only (workflow_call), every job behind the same-repository gate."""
    doc = yaml.safe_load(text)
    on = doc.get("on", doc.get(True)) or {}
    out = [] if isinstance(on, dict) and set(on) == {"workflow_call"} else [f"{OWNED} has a trigger but workflow_call"]
    for job_name, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict) or SAME_REPOSITORY_GATE not in str(job.get("if", "")):
            out.append(f"{OWNED}:{job_name} does not hold the same-repository gate")
        if "uses" in (job or {}):
            out.append(f"{OWNED}:{job_name} calls another workflow")
    return out


def fetch_findings(text: str, *more: str) -> list[str]:
    docs = [yaml.safe_load(t) for t in (text, *more)]
    steps = str([step for doc in docs for job in (doc.get("jobs") or {}).values() for step in job.get("steps") or []
                 if isinstance(step, dict) and step.get("id") == "fetch"])
    if "ref=ci-stable" in steps and "${{ vars.CI_INFRA_PIN }}" in steps and not re.search(
            r"github\.(head_ref|event\.pull_request)|inputs\.", steps):
        return []
    return [f"{REUSABLE} fetches a ref other than ci-stable or vars.CI_INFRA_PIN (a pull request could pick it)"]


class OverlaySteps(unittest.TestCase):
    def test_every_job_reading_scripts_ci_lays_ci_stable_first(self) -> None:
        owned = [(WORKFLOWS / OWNED).read_text()] if (WORKFLOWS / OWNED).is_file() else []
        reads, bad = readers(), fetch_findings((WORKFLOWS / REUSABLE).read_text(), *owned)
        bad += [f for text in owned for f in owned_findings(text)]
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name not in EXEMPT | {REUSABLE, OWNED}:
                bad += findings(p.name, p.read_text(), reads)
        self.assertEqual(bad, [], f"{GUARD} RFD 0284 overlay: run cmux-infra cmux/artifact_overlay_steps.py on this "
                         "checkout:\n  " + "\n  ".join(bad))

    def test_the_guard_sees_a_missing_lay_step_and_a_stray_token(self) -> None:
        wf = """on: push
jobs:
  build:
    runs-on: x
    env:
      T: ${{ secrets.CI_INFRA_DEPLOY_KEY }}
    steps:
      - uses: actions/checkout@abc
      - run: scripts/ci/check.sh
"""
        got = findings("w.yml", wf, {"scripts/ci"})
        self.assertEqual(len(got), 2, got)
        self.assertIn("no lay step since", got[1])
        laid = wf.replace("    env:\n      T: ${{ secrets.CI_INFRA_DEPLOY_KEY }}\n", "    needs: ci-infra-overlay\n") \
            .replace("      - run: scripts", f"      - name: \"{LAY}\"\n        uses: actions/download-artifact@x\n"
                     "      - run: scripts")
        self.assertEqual(findings("w.yml", laid, {"scripts/ci"}), [])

    def test_the_overlay_job_takes_only_the_same_repository_gate(self) -> None:
        wf = ("on: pull_request_target\njobs:\n  ci-infra-overlay:\n    uses: ./.github/workflows/ci-infra-overlay.yml\n"
              "    with:\n      name: x\n")
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        gated = wf.replace("    with:", f"    if: ${{{{ {SAME_REPOSITORY_GATE} }}}}\n    with:")
        self.assertEqual(findings("w.yml", gated, {"scripts/ci"}), [])
        other = wf.replace("    with:", "    if: ${{ github.actor == 'x' }}\n    with:")
        self.assertEqual(findings("w.yml", other, {"scripts/ci"}),
                         ["w.yml:ci-infra-overlay carries a condition other than the same-repository gate"])
        runs = wf.replace("    with:", "    runs-on: x\n    with:")
        self.assertEqual(findings("w.yml", runs, {"scripts/ci"}), ["w.yml:ci-infra-overlay is not a bare call of "
                                                                   "ci-infra-overlay.yml"])

    def test_only_the_overlay_calls_the_owned_overlay_and_every_owned_job_is_gated(self) -> None:
        caller = f"on: push\njobs:\n  fetch:\n    uses: ./.github/workflows/{OWNED}\n"
        self.assertEqual(findings("w.yml", caller, {"scripts/ci"}), [f"w.yml:fetch calls {OWNED} (only {REUSABLE} may)"])
        owned = (f"on:\n  workflow_call:\njobs:\n  fetch:\n    if: ${{{{ ({SAME_REPOSITORY_GATE}) && !inputs.public }}}}\n"
                 "    runs-on: x\n    steps: []\n")
        self.assertEqual(owned_findings(owned), [])
        self.assertEqual(owned_findings(owned.replace(SAME_REPOSITORY_GATE, "true")),
                         [f"{OWNED}:fetch does not hold the same-repository gate"])
        self.assertEqual(owned_findings(owned.replace("  workflow_call:\n", "  workflow_call:\n  push:\n")),
                         [f"{OWNED} has a trigger but workflow_call"])

    def test_the_ref_check_reads_the_owned_overlay_too(self) -> None:
        fetch = ("jobs:\n  fetch:\n    steps:\n      - id: fetch\n        env:\n          P: ${{ vars.CI_INFRA_PIN }}\n"
                 "        run: ref=ci-stable\n")
        empty = "jobs:\n  hosted:\n    steps: []\n"
        self.assertEqual(fetch_findings(empty, fetch), [])
        self.assertTrue(fetch_findings(empty))
        self.assertTrue(fetch_findings(empty, fetch.replace("ref=ci-stable", "ref=${{ github.head_ref }}")))


if __name__ == "__main__":
    unittest.main()
