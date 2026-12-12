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
- an overlay outside the nested checkout where a step runs scripts/ci;
- an overlay job that is not a bare call of ci-infra-overlay.yml, or a fetch there whose ref a pull request could
  pick: only ci-stable or vars.CI_INFRA_PIN;
- CI_INFRA_DEPLOY_KEY (or the retired CI_INFRA_READ_TOKEN) in any job but ci-infra-overlay;
- a workflow that lays ci-stable and also starts on an event of its own (push, dispatch, schedule, workflow_run)
  with no ci-infra-overlay job that every laying job needs: on that event no caller uploads the overlay, so its lay
  steps download 0 artifacts and the jobs test against cmux's own stale scripts/ci and tests (cmux-next-guards.yml's
  push runs, 48765936146 at 2027d3497b). A workflow_call with secrets does not make it only called.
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
TREE_RE = re.compile(r"actions/checkout@|\*a-checkout|mirror-checkout|unpack\.sh unpack|git checkout FETCH_HEAD --|/var/lib/cmux-git/cmux\.git|steps\.checkout\.outcome == 'failure'")
# The language-boundaries check runs the base's own copy by design, and a change to its workflow is Leo's call
# (.github/language-boundaries.toml). update-homebrew checks out only manaflow-ai/homebrew-cmux. nightly.yml runs
# its own per-job ci-stable step (cmux#78289, fail-closed since cmux#78503), whose jobs already hold release secrets.
# nightly-sign.yml's shadow jobs name no secret in any form (tests/test_nightly_sign_shadow_workflow.py), and every
# secret-reading step of app-ffi-release.yml runs only on the release ref (tests/test_ci_release_publish_tag_gate.py):
# both run cmux's own copy until RFD 0284 Pass B gives them a route that holds no token there. The NIGHTLY workflow
# family deliberately runs its checked-in scripts, and changed-tests.yml intentionally runs the PR checkout's scripts
# and tests, so an overlay artifact must never replace them.
CHECKED_IN_WORKFLOWS = {
    "auto-resume-nightly-notarization.yml", "bench-baselines-nightly.yml", "billing-nightly.yml",
    "ios-internal-nightly-trigger.yml", "ios-internal-nightly.yml", "nightly-compilation-cache.yml",
    "nightly-golden-compile.yml", "nightly-interaction-latency.yml", "nightly-next-canary.yml",
    "nightly-next-feed-watch.yml", "nightly-next-health.yml", "nightly-next-launch-smoke.yml",
    "nightly-next-rollback-drill.yml", "nightly-next-rollback.yml", "nightly-next-supersede.yml",
    "nightly-next-tick.yml", "nightly-next-train.yml", "nightly-next-update-e2e.yml", "nightly-next-verdict.yml",
    "nightly-pr-build.yml", "nightly-speed.yml", "nightly-tag-permission-probe.yml",
    "repair-nightly-appcast-content-types.yml", "resume-nightly-notarization.yml",
    "cmux-tui-tree-loop.yml", "nightly-sim.yml",
}
EXEMPT = {"language-boundaries.yml", "update-homebrew.yml", "nightly.yml", "nightly-sign.yml", "app-ffi-release.yml",
          "changed-tests.yml"} | CHECKED_IN_WORKFLOWS
# cmux-tui-artifacts.yml keep-feat-channel must start before the publisher ends, with no needs
# (tests/test_cmux_tui_dispatch_points_channel.py, a file cmux-infra owns): it runs cmux's own copy until that test,
# changed in cmux-infra, reaches cmux.
EXEMPT_JOBS = {("cmux-tui-artifacts.yml", "keep-feat-channel")}
# The pool-token helper is checked out from the base into a separate directory. It must not reset the overlay state
# for the workflow's source checkout, and its own pinned scripts/ci copy does not take the source checkout's overlay.
AUXILIARY_CHECKOUTS = {".ci-pool-mint"}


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


def own_events(doc: dict) -> set[str]:
    """The events a workflow starts on by itself: every trigger but workflow_call."""
    on = doc.get("on", doc.get(True)) or {}
    return set([on] if isinstance(on, str) else on) - {"workflow_call"}


# Workflows that lay ci-stable and start on an event of their own, yet some laying job does not need a
# ci-infra-overlay job of the workflow's own. Each is a follow-up; the set only shrinks (one that is wired fails the
# test below until it leaves the set).
OWN_EVENT_UNWIRED = {
    "cloud-ops-served-by-platform.yml", "cloud-vm-image-bake.yml", "cmux-next-fast-gates.yml", "cmux-tui-spec.yml",
    "ios-review-gate.yml", "mobile-old-phones.yml",
}


def own_event_findings(name: str, text: str) -> list[str]:
    """findings() for a workflow that starts on its own event, judged as if nothing ever called it."""
    doc = yaml.safe_load(text)
    if LAY not in text or not own_events(doc):
        return []
    return [f for f in findings(name, text, set(), called=False) if f"does not need {JOB}" in f]


def cmux_tree(step: dict) -> bool:
    text = str(step)
    repo = str((step.get("with") or {}).get("repository", "")) if isinstance(step.get("with"), dict) else ""
    return bool(TREE_RE.search(text)) and repo in ("", "manaflow-ai/cmux", "${{ github.repository }}")


def findings(name: str, text: str, reads: set[str], called: bool | None = None) -> list[str]:
    doc = yaml.safe_load(text)
    called = only_called(doc) if called is None else called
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
            continue
        tree, laid = False, False
        checkout_paths, destinations = set(), set()
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            if step.get("name") == LAY:
                laid = True
                destinations.add(str((step.get("with") or {}).get("path", "")).rstrip("/"))
                if not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            # The live-base compile preflight stages the overlay outside the checkout while it detaches the root.
            # It uses the same artifact shape as the ordinary lay step, but its name documents why it cannot write
            # scripts/ci yet. Treat the download as a lay for ordering purposes instead of mistaking its path for a
            # script invocation.
            download = step.get("uses", "")
            with_args = step.get("with") or {}
            if (isinstance(download, str) and download.startswith("actions/download-artifact@") and
                    with_args.get("pattern") == "ci-infra-overlay-*"):
                laid = True
                destinations.add(str(with_args.get("path", "")).rstrip("/"))
                if not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            # The composite lay action (.github/actions/ci-infra-lay, called locally or by sha) fetches ci-infra/stable
            # itself inside the job, so it lays with no ci-infra-overlay job to need (#81419's smoke job).
            if isinstance(download, str) and download.split("@")[0].rstrip("/").endswith(".github/actions/ci-infra-lay"):
                laid = True
                destinations.add(str(with_args.get("path", "")).rstrip("/"))
                continue
            if cmux_tree(step):
                checkout = str((step.get("with") or {}).get("path", ".")).rstrip("/")
                if checkout in AUXILIARY_CHECKOUTS:
                    checkout_paths.add(checkout)
                    continue
                tree, laid = True, False
                if checkout not in ("", "."):
                    checkout_paths.add(checkout)
                destinations.discard(checkout + "/scripts/ci")
                continue
            cwd = (step.get("working-directory") or
                   ((job.get("defaults") or {}).get("run") or {}).get("working-directory") or
                   ((doc.get("defaults") or {}).get("run") or {}).get("working-directory") or ".")
            # A shell comment that names scripts/ci reads nothing (#81447's compile-check names job_deadline.sh in one).
            run = step.get("run")
            step_text = str({**step, "run": "\n".join(line for line in run.splitlines()
                                                     if not line.lstrip().startswith("#"))}
                            if isinstance(run, str) else step)
            reads_from_auxiliary_checkout = any(
                path in AUXILIARY_CHECKOUTS and
                (f"{path}/scripts/ci" in step_text or f"{path}/scripts/ci" in str(cwd))
                for path in checkout_paths
            )
            if (tree and laid and any(p in cwd for p in checkout_paths) and
                    re.search(r"(?<![\w./$])scripts/ci/", str(step.get("run", ""))) and
                    cwd.rstrip("/") + "/scripts/ci" not in destinations):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} in {cwd!r}, "
                           f"but lays it at {sorted(destinations)!r}")
                break
            overlay_only = (str(step.get("uses", "")).startswith("actions/download-artifact@") and
                            (step.get("with") or {}).get("pattern") == "ci-infra-overlay-*")
            if (tree and not laid and not overlay_only and not reads_from_auxiliary_checkout
                    and any(r in step_text for r in reads)):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} with no lay step since "
                           "its last checkout")
                break
    return out


def fetch_findings(text: str) -> list[str]:
    doc = yaml.safe_load(text)
    steps = str([step for job in (doc.get("jobs") or {}).values() for step in job.get("steps") or []
                 if isinstance(step, dict) and step.get("id") == "fetch"])
    if "ref=ci-stable" in steps and "${{ vars.CI_INFRA_PIN }}" in steps and not re.search(
            r"github\.(head_ref|event\.pull_request)|inputs\.", steps):
        return []
    return [f"{REUSABLE} fetches a ref other than ci-stable or vars.CI_INFRA_PIN (a pull request could pick it)"]


class OverlaySteps(unittest.TestCase):
    def test_every_job_reading_scripts_ci_lays_ci_stable_first(self) -> None:
        reads, bad = readers(), fetch_findings((WORKFLOWS / REUSABLE).read_text())
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name not in EXEMPT | {REUSABLE}:
                bad += findings(p.name, p.read_text(), reads)
        # One subTest per finding, so each offender prints its own "FAIL: ... (finding=...)" line. One list assert
        # printed a single FAIL line whatever it named, and new_red_only.sh compares those lines: with the base
        # already red here (cmux-tui-tree-loop.yml), #80221 (8618d0afaec3) added the compile preflight job and the
        # check read "red on the base too" and passed; #80357 (ff9421929799) then added 10 more jobs.
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"{GUARD} RFD 0284 overlay: run cmux-infra cmux/artifact_overlay_steps.py on this "
                          f"checkout: {finding}")

    def test_a_workflow_starting_on_its_own_event_has_its_own_overlay_job(self) -> None:
        unwired = {}
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name not in EXEMPT | {REUSABLE}:
                got = own_event_findings(p.name, p.read_text())
                if got:
                    unwired[p.name] = got
        new = {k: v for k, v in unwired.items() if k not in OWN_EVENT_UNWIRED}
        self.assertEqual(new, {}, f"{GUARD} RFD 0284 overlay: these start on an event of their own, where no caller "
                         f"uploads ci-stable; add a {JOB} job (a bare call of {REUSABLE}) and make every laying job "
                         "need it:\n  " + "\n  ".join(f for v in new.values() for f in v))
        self.assertEqual(OWN_EVENT_UNWIRED - set(unwired), set(), f"{GUARD} wired now: drop it from OWN_EVENT_UNWIRED")

    def test_the_own_event_guard_sees_a_callee_with_a_push_trigger(self) -> None:
        wf = f"""on:
  workflow_call:
    secrets:
      T:
        required: false
  push:
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
      - name: "{LAY}"
        uses: actions/download-artifact@x
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        self.assertIn(f"does not need {JOB}", own_event_findings("w.yml", wf)[0])
        wired = wf.replace("jobs:\n", f"jobs:\n  {JOB}:\n    uses: ./.github/workflows/{REUSABLE}\n") \
            .replace("    steps:", f"    needs: {JOB}\n    steps:")
        self.assertEqual(own_event_findings("w.yml", wired), [])
        self.assertEqual(own_event_findings("w.yml", wf.replace("  push:\n", "")), [])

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

    def test_the_guard_sees_an_overlay_outside_the_readers_checkout(self) -> None:
        for cwd in ("nested", "${{ startsWith(runner.name, 'pool-') && '.' || 'nested' }}"):
            with self.subTest(cwd=cwd):
                wf = f"""on:
  workflow_call:
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
        with:
          path: nested
      - name: "{LAY}"
        uses: actions/download-artifact@x
        with:
          path: scripts/ci
      - working-directory: {cwd}
        run: python3 scripts/ci/check.py
"""
                self.assertIn("but lays it at", findings("w.yml", wf, {"scripts/ci"})[0])
                corrected = wf.replace("path: scripts/ci", f"path: {cwd}/scripts/ci")
                self.assertEqual(findings("w.yml", corrected, {"scripts/ci"}), [])

    def test_the_guard_allows_scripts_ci_from_a_second_checkout(self) -> None:
        wf = """on: push
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
        with:
          path: .ci-pool-mint
      - name: Run the checked-in helper from the pinned checkout
        run: python3 .ci-pool-mint/scripts/ci/check.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])

    def test_the_pool_token_checkout_does_not_reset_the_source_overlay(self) -> None:
        wf = """on:
  workflow_call:
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
      - name: Lay ci-stable scripts/ci (RFD 0284)
        uses: actions/download-artifact@x
        with:
          path: scripts/ci
      - uses: actions/checkout@abc
        with:
          path: .ci-pool-mint
      - name: Run the source checkout helper
        run: python3 scripts/ci/check.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])

    def test_the_guard_counts_the_lay_action_and_ignores_shell_comments(self) -> None:
        wf = """on: pull_request
jobs:
  smoke:
    steps:
      - uses: actions/checkout@abc
      - name: Lay scripts/ci
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - run: find scripts/ci -type f
  compile:
    steps:
      - uses: actions/checkout@abc
      - run: |
          # no scripts/ci/job_deadline.sh here
          echo ok
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        by_sha = wf.replace("./.github/actions/ci-infra-lay", "manaflow-ai/cmux/.github/actions/ci-infra-lay@abc")
        self.assertEqual(findings("w.yml", by_sha, {"scripts/ci"}), [])
        other_action = wf.replace("./.github/actions/ci-infra-lay", "./.github/actions/other")
        self.assertEqual(len(findings("w.yml", other_action, {"scripts/ci"})), 1)
        real_read = wf.replace("# no scripts/ci", "cat scripts/ci")
        self.assertEqual(len(findings("w.yml", real_read, {"scripts/ci"})), 1)


if __name__ == "__main__":
    unittest.main()
