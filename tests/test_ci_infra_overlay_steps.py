#!/usr/bin/env python3
"""Check that each scripts/ci reader gets ci-stable after checkout (RFD 0284).

The composite action ./.github/actions/ci-infra-lay resolves stable in the reader job itself, holds no deploy
credential and must target the reader's tree. The ci-infra-overlay job and its artifact lays are retired (cmux#82568):
a workflow that brings either back fails here.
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
RETIRED_JOB = "ci-infra-overlay"
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
RETIRED_REUSABLE = "ci-infra-overlay.yml"
RETIRED_ARTIFACT = re.compile(r"ci-infra-(?:overlay|tests)-")
TREE_RE = re.compile(r"actions/checkout@|\*a-checkout|mirror-checkout|unpack\.sh unpack|git checkout FETCH_HEAD --|/var/lib/cmux-git/cmux\.git|steps\.checkout\.outcome == 'failure'")
# The language-boundaries check runs the base's own copy by design, and a change to its workflow is Leo's call
# (.github/language-boundaries.toml). update-homebrew checks out only manaflow-ai/homebrew-cmux. nightly.yml runs
# its own per-job ci-stable step (cmux#78289, fail-closed since cmux#78503), whose jobs already hold release secrets.
# nightly-sign.yml's shadow jobs name no secret in any form (tests/test_nightly_sign_shadow_workflow.py), and every
# secret-reading step of app-ffi-release.yml runs only on the release ref (tests/test_ci_release_publish_tag_gate.py):
# both run cmux's own copy until RFD 0284 Pass B gives them a route that holds no token there. The NIGHTLY workflow
# family deliberately runs its checked-in scripts, and changed-tests.yml intentionally runs the PR checkout's scripts
# and tests, so a lay must never replace them.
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
# nightly-build-app.yml is nightly.yml's build-nightly-app job moved into a reusable workflow (cmux#82665) to keep
# nightly.yml under its size budget: the same job, so the same per-job ci-stable step and the same exemption.
EXEMPT = {"language-boundaries.yml", "update-homebrew.yml", "nightly.yml", "nightly-build-app.yml", "nightly-sign.yml",
          "app-ffi-release.yml", "changed-tests.yml"} | CHECKED_IN_WORKFLOWS
# cmux-tui-artifacts.yml keep-feat-channel must start before the publisher ends, with no needs
# (tests/test_cmux_tui_dispatch_points_channel.py, a file cmux-infra owns): it runs cmux's own copy until that test,
# changed in cmux-infra, reaches cmux.
EXEMPT_JOBS = {("cmux-tui-artifacts.yml", "keep-feat-channel")}
# The pool-token helper is checked out from the base into a separate directory. It must not reset the overlay state
# for the workflow's source checkout, and its own pinned scripts/ci copy does not take the source checkout's overlay.
# .fleet-client is the sparse checkout of only the fleet-client action a packed-slot job fetches cmux-ci with: the
# job's `--script scripts/ci/...` names a script the fleet host runs from its own tree, not this checkout (cmux#81963).
AUXILIARY_CHECKOUTS = {".ci-pool-mint", ".fleet-client"}


def readers() -> set[str]:
    manifest = ROOT / ".github" / "ci-infra.manifest"
    tests = set()
    if manifest.exists():
        tests = {line.split()[1] for line in manifest.read_text().splitlines()
                 if line.strip() and not line.startswith("#") and line.split()[1].startswith("tests/")}
    return {"scripts/ci"} | tests


def cmux_tree(step: dict) -> bool:
    text = str(step)
    repo = str((step.get("with") or {}).get("repository", "")) if isinstance(step.get("with"), dict) else ""
    return bool(TREE_RE.search(text)) and repo in ("", "manaflow-ai/cmux", "${{ github.repository }}")


def retired_findings(name: str, jobs: dict) -> list[str]:
    """The retired ci-infra-overlay form (cmux#82568): its job, a need of it, or a lay of its artifact."""
    out = []
    for job_name, job in jobs.items():
        if job_name == RETIRED_JOB or RETIRED_REUSABLE in str(job.get("uses", "")):
            out.append(f"{name}:{job_name} is the retired {RETIRED_JOB} job")
        needs = job.get("needs") or []
        if RETIRED_JOB in ([needs] if isinstance(needs, str) else needs) or f"needs.{RETIRED_JOB}." in str(job.get("if", "")):
            out.append(f"{name}:{job_name} needs the retired {RETIRED_JOB} job")
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            args = step.get("with") if isinstance(step.get("with"), dict) else {}
            artifact = str(args.get("pattern") or args.get("name") or "")
            if (str(step.get("uses", "")).startswith(("actions/download-artifact@", "actions/upload-artifact@"))
                    and RETIRED_ARTIFACT.match(artifact)):
                out.append(f"{name}:{job_name} moves the retired {artifact} artifact at step {step.get('name')!r}")
    return out


def findings(name: str, text: str, reads: set[str]) -> list[str]:
    doc = yaml.safe_load(text)
    jobs = {k: j for k, j in (doc.get("jobs") or {}).items() if isinstance(j, dict)}
    out = retired_findings(name, jobs)
    for job_name, job in jobs.items():
        dumped = str(job)
        for secret in ("CI_INFRA_DEPLOY_KEY", "CI_INFRA_READ_TOKEN"):
            if secret in dumped:
                out.append(f"{name}:{job_name} holds {secret} (the lay action reads ci-stable with none)")
        if (name, job_name) in EXEMPT_JOBS or job_name == RETIRED_JOB:
            continue
        tree, laid = False, False
        checkout_paths, destinations = set(), set()
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            uses = str(step.get("uses", ""))
            args = step.get("with") or {}
            dest = str(args.get("path", "")).rstrip("/")
            # Check the action before the label: both forms use the same name.
            # A job whose only cmux tree is nested calls the action from that checkout (./NESTED/.github/actions/...).
            inline = (re.fullmatch(r"\./(?:[\w.-]+/)*\.github/actions/ci-infra-lay", uses) is not None or
                      uses.startswith("manaflow-ai/cmux/.github/actions/ci-infra-lay@"))
            public = re.fullmatch(r"\./(?:[\w.-]+/)*\.github/actions/ci-infra-stable", uses) is not None
            if public:
                # The public action takes the checkout root, not the scripts/ci directory.
                checkout = str(args.get("path") or ".").rstrip("/")
                if checkout != "." and (checkout not in checkout_paths or ".." in checkout.split("/")):
                    out.append(f"{name}:{job_name} invalid public scripts lay checkout {checkout!r}")
                    continue
                dest = "scripts/ci" if checkout == "." else f"{checkout}/scripts/ci"
            if inline and args.get("what", "scripts") == "tests":
                continue
            if public or (inline and args.get("what", "scripts") == "scripts"):
                if not (dest == "scripts/ci" or dest.endswith("/scripts/ci") or
                        dest == "${{ runner.temp }}/ci-infra-overlay"):
                    out.append(f"{name}:{job_name} invalid scripts lay destination {dest!r}")
                    continue
                laid = True
                destinations.add(dest)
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
            if (tree and not laid and not reads_from_auxiliary_checkout
                    and any(r in step_text for r in reads)):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} with no lay step since "
                           "its last checkout")
                break
    return out


class OverlaySteps(unittest.TestCase):
    def test_every_job_reading_scripts_ci_lays_ci_stable_first(self) -> None:
        reads = readers()
        bad = [f"{RETIRED_REUSABLE} is retired (cmux#82568)"] if (WORKFLOWS / RETIRED_REUSABLE).exists() else []
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name in EXEMPT:
                bad += retired_findings(p.name, {k: j for k, j in (yaml.safe_load(p.read_text()).get("jobs") or {}).items()
                                                 if isinstance(j, dict)})
            elif p.name != RETIRED_REUSABLE:
                bad += findings(p.name, p.read_text(), reads)
        # One subTest per finding, so each offender prints its own "FAIL: ... (finding=...)" line. One list assert
        # printed a single FAIL line whatever it named, and new_red_only.sh compares those lines: with the base
        # already red here (cmux-tui-tree-loop.yml), #80221 (8618d0afaec3) added the compile preflight job and the
        # check read "red on the base too" and passed; #80357 (ff9421929799) then added 10 more jobs.
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"{GUARD} RFD 0284 lay: run cmux-infra cmux/artifact_overlay_steps.py on this "
                          f"checkout, or lay with ./.github/actions/ci-infra-lay: {finding}")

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
        laid = wf.replace("    env:\n      T: ${{ secrets.CI_INFRA_DEPLOY_KEY }}\n", "") \
            .replace("      - run: scripts", f"      - name: \"{LAY}\"\n        uses: ./.github/actions/ci-infra-lay\n"
                     "        with: {path: scripts/ci}\n      - run: scripts")
        self.assertEqual(findings("w.yml", laid, {"scripts/ci"}), [])

    def test_the_guard_refuses_the_retired_overlay_form(self) -> None:
        wf = f"""on: push
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
  build:
    needs: ci-infra-overlay
    steps:
      - uses: actions/checkout@abc
      - name: "{LAY}"
        uses: actions/download-artifact@x
        with: {{pattern: ci-infra-overlay-*, path: scripts/ci}}
      - run: scripts/ci/check.sh
"""
        got = findings("w.yml", wf, {"scripts/ci"})
        for want in ("is the retired ci-infra-overlay job", "needs the retired ci-infra-overlay job",
                     "moves the retired ci-infra-overlay-* artifact", "no lay step since"):
            with self.subTest(want=want):
                self.assertTrue(any(want in g for g in got), got)
        # An exempt workflow runs its own scripts, but it may not bring the overlay back either.
        self.assertEqual(len(retired_findings("nightly.yml", yaml.safe_load(wf)["jobs"])), 3)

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
        uses: ./.github/actions/ci-infra-lay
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
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - uses: actions/checkout@abc
        with:
          path: .ci-pool-mint
      - name: Run the source checkout helper
        run: python3 scripts/ci/check.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])

    def test_the_guard_counts_public_lay_only_at_a_checkout(self) -> None:
        wf = """on: push
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
      - uses: ./.github/actions/ci-infra-stable
      - run: python3 scripts/ci/check.py
"""
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), [])
        for path in (".", "scripts/ci", "../outside"):
            with self.subTest(path=path):
                explicit = wf.replace(
                    "uses: ./.github/actions/ci-infra-stable",
                    f"uses: ./.github/actions/ci-infra-stable\n        with: {{path: {path}}}",
                )
                bad = findings("w.yml", explicit, {"scripts/ci"})
                if path == ".":
                    self.assertEqual(bad, [])
                else:
                    self.assertIn("invalid public scripts lay checkout", bad[0])
        nested = wf.replace(
            "uses: actions/checkout@abc", "uses: actions/checkout@abc\n        with: {path: nested}",
        ).replace(
            "uses: ./.github/actions/ci-infra-stable",
            "uses: ./nested/.github/actions/ci-infra-stable\n        with: {path: nested}",
        ).replace(
            "- run: python3", "- working-directory: nested\n        run: python3",
        )
        self.assertEqual(findings("w.yml", nested, {"scripts/ci"}), [])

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
        named = wf.replace("Lay scripts/ci", LAY)
        self.assertEqual(findings("w.yml", named, {"scripts/ci"}), [])
        wrong = named.replace("path: scripts/ci", "what: tests\n          path: tests")
        self.assertTrue(findings("w.yml", wrong, {"scripts/ci"}))
        by_sha = wf.replace("./.github/actions/ci-infra-lay", "manaflow-ai/cmux/.github/actions/ci-infra-lay@abc")
        self.assertEqual(findings("w.yml", by_sha, {"scripts/ci"}), [])
        other_action = wf.replace("./.github/actions/ci-infra-lay", "./.github/actions/other")
        self.assertEqual(len(findings("w.yml", other_action, {"scripts/ci"})), 1)
        real_read = wf.replace("# no scripts/ci", "cat scripts/ci")
        self.assertEqual(len(findings("w.yml", real_read, {"scripts/ci"})), 1)


if __name__ == "__main__":
    unittest.main()
