#!/usr/bin/env python3
"""Check that each scripts/ci reader gets ci-stable after checkout (RFD 0284).

Artifact downloads need an upstream producer unless the calling workflow
provides it. The composite action resolves stable in the reader job itself.
Both forms keep deploy credentials out of the reader and must target its tree.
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
            download = (uses.startswith("actions/download-artifact@") and
                        (args.get("pattern") == "ci-infra-overlay-*" or args.get("name") == "ci-infra-overlay-run"))
            if download or public or (inline and args.get("what", "scripts") == "scripts"):
                if not (dest == "scripts/ci" or dest.endswith("/scripts/ci") or
                        dest == "${{ runner.temp }}/ci-infra-overlay"):
                    out.append(f"{name}:{job_name} invalid scripts lay destination {dest!r}")
                    continue
                laid = True
                destinations.add(dest)
                if download and not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            # cmux#81480 pins the fleet client to the workflow commit on
            # the legacy branch. The writer adds a lay on migration, so this
            # exception expires with that workflow's producer.
            if (JOB in jobs and (name, job_name) == ("ios-sim-linux-build.yml", "build-fleet")
                    and uses.startswith("actions/checkout@") and args.get("ref") == "${{ github.workflow_sha }}"
                    and "/scripts/ci/fleet_ios_build.py" in args.get("sparse-checkout", "").splitlines()):
                tree, laid = True, True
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


def fetch_findings(text: str) -> list[str]:
    doc = yaml.safe_load(text)
    steps = str([step for job in (doc.get("jobs") or {}).values() for step in job.get("steps") or []
                 if isinstance(step, dict) and step.get("id") == "fetch"])
    if "ref=ci-stable" in steps and "${{ vars.CI_INFRA_PIN }}" in steps and not re.search(
            r"github\.(head_ref|event\.pull_request)|inputs\.", steps):
        return []
    return [f"{REUSABLE} fetches a ref other than ci-stable or vars.CI_INFRA_PIN (a pull request could pick it)"]


LAY_ACTION = ".github/actions/ci-infra-lay"


def mirror_lay_findings(name: str, text: str) -> list[str]:
    """A job that lays ci-stable with ./.github/actions/ci-infra-lay needs that action in its checkout. The fallback
    actions/checkout lists it in sparse-checkout; the host-mirror checkout before it must list it too, or every run the
    mirror serves fails at the lay step with "Can't find 'action.yml'" (cmux-tui-tree-loop.yml after #82191)."""
    doc = yaml.safe_load(text) or {}
    bad = []
    for job_name, job in (doc.get("jobs") or {}).items():
        steps = [s for s in (job or {}).get("steps") or [] if isinstance(s, dict)]
        if not any(str(s.get("uses", "")) == "./" + LAY_ACTION for s in steps):
            continue
        fallback = {str((s.get("with") or {}).get("path", ".")).strip("/") or "."
                    for s in steps if str(s.get("uses", "")).startswith("actions/checkout@")
                    and LAY_ACTION in str((s.get("with") or {}).get("sparse-checkout", ""))}
        for s in steps:
            w = s.get("with") or {}
            if s.get("uses") != "./.github/actions/mirror-checkout" or not w.get("sparse"):
                continue
            path = str(w.get("path", ".")).strip("/") or "."
            listed = [line.strip().strip("/") for line in str(w["sparse"]).splitlines()]
            # Only a checkout at the workspace root can hold ./.github/actions/ci-infra-lay for a uses: line.
            if path == "." and path in fallback and not any(e in (LAY_ACTION, ".github/actions", ".github") for e in listed):
                bad.append(f"{name} job {job_name}: the mirror checkout at {path} leaves out {LAY_ACTION}, "
                           "which its fallback checkout lists")
    return bad


class OverlaySteps(unittest.TestCase):
    def test_every_job_reading_scripts_ci_lays_ci_stable_first(self) -> None:
        producer = WORKFLOWS / REUSABLE
        reads, bad = readers(), fetch_findings(producer.read_text()) if producer.exists() else []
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
                     "        with: {pattern: ci-infra-overlay-*, path: scripts/ci}\n      - run: scripts")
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
          pattern: ci-infra-overlay-*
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
          pattern: ci-infra-overlay-*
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


    def test_a_mirror_checkout_brings_the_lay_action_its_fallback_brings(self) -> None:
        bad = [f for p in sorted(WORKFLOWS.glob("*.y*ml")) for f in mirror_lay_findings(p.name, p.read_text())]
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"{GUARD} add {LAY_ACTION} to the mirror checkout's sparse list: {finding}")

    def test_the_mirror_lay_guard_sees_a_missing_path(self) -> None:
        wf = """on: push
jobs:
  pass:
    runs-on: x
    steps:
      - uses: ./.github/actions/mirror-checkout
        with:
          sparse: |
            scripts/ci
      - uses: actions/checkout@abc
        with:
          sparse-checkout: |
            scripts/ci
            .github/actions/ci-infra-lay
      - uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
"""
        self.assertEqual(len(mirror_lay_findings("w.yml", wf)), 1)
        fixed = wf.replace("          sparse: |\n            scripts/ci\n",
                           "          sparse: |\n            scripts/ci\n            .github/actions/ci-infra-lay\n")
        self.assertEqual(mirror_lay_findings("w.yml", fixed), [])
        elsewhere = wf.replace("      - uses: actions/checkout@abc\n        with:\n",
                               "      - uses: actions/checkout@abc\n        with:\n          path: other\n")
        self.assertEqual(mirror_lay_findings("w.yml", elsewhere), [])

if __name__ == "__main__":
    unittest.main()
