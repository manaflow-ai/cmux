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
- a workflow with any trigger besides workflow_call whose lay step does not need its own ci-infra-overlay job: a push,
  dispatch or schedule run of it had no artifact, so the lay laid nothing (cmux-tui-spec.yml, run 48816414727: a
  missing scripts/ci/playwright-install.sh). A workflow_call that declares secrets no longer exempts it;
- a lay step not followed by "Keep ci-stable script modes (RFD 0284)" with the same condition and path, or an overlay
  upload with no .ci-stable-exec list before it: artifacts drop file modes, so a script cmux has no copy of was laid
  0644 and failed with Permission denied (run 48829066328).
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
KEEP = "Keep ci-stable script modes (RFD 0284)"
REUSABLE = "ci-infra-overlay.yml"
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
    return len(on) == 1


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
        all_steps = job.get("steps") or []
        for at, step in enumerate(all_steps):
            if not isinstance(step, dict):
                continue
            if step.get("name") == LAY:
                laid = True
                nxt = all_steps[at + 1] if at + 1 < len(all_steps) else {}
                lay_path = str((step.get("with") or {}).get("path", ""))
                if not (isinstance(nxt, dict) and nxt.get("name") == KEEP and nxt.get("if") == step.get("if")
                        and str((nxt.get("env") or {}).get("LAID", "")) == lay_path
                        and ".ci-stable-exec" in str(nxt.get("run", ""))):
                    out.append(f"{name}:{job_name} lays {lay_path!r} with no {KEEP!r} step right after it "
                               "(same if, env LAID the lay path): the artifact drops file modes")
                destinations.add(str((step.get("with") or {}).get("path", "")).rstrip("/"))
                if not called and JOB not in upstream(job_name):
                    out.append(f"{name}:{job_name} lays scripts/ci but does not need {JOB}")
                continue
            if cmux_tree(step):
                tree, laid = True, False
                checkout = str((step.get("with") or {}).get("path", ".")).rstrip("/")
                if checkout not in ("", "."):
                    checkout_paths.add(checkout)
                destinations.discard(checkout + "/scripts/ci")
                continue
            cwd = (step.get("working-directory") or
                   ((job.get("defaults") or {}).get("run") or {}).get("working-directory") or
                   ((doc.get("defaults") or {}).get("run") or {}).get("working-directory") or ".")
            if (tree and laid and any(p in cwd for p in checkout_paths) and
                    re.search(r"(?<![\w./$])scripts/ci/", str(step.get("run", ""))) and
                    cwd.rstrip("/") + "/scripts/ci" not in destinations):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} in {cwd!r}, "
                           f"but lays it at {sorted(destinations)!r}")
                break
            # A step's name is prose: "Stage ci-stable scripts/ci outside checkout" downloads to RUNNER_TEMP and
            # reads nothing (cmux-next-compile-preflight.yml).
            if tree and not laid and any(r in str({k: v for k, v in step.items() if k != "name"}) for r in reads):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} with no lay step since "
                           "its last checkout")
                break
    return out


def fetch_findings(text: str) -> list[str]:
    doc = yaml.safe_load(text)
    steps = str([step for job in (doc.get("jobs") or {}).values() for step in job.get("steps") or []
                 if isinstance(step, dict) and step.get("id") == "fetch"])
    uploads = [(job, i) for job in (doc.get("jobs") or {}).values() for i, step in enumerate(job.get("steps") or [])
               if isinstance(step, dict) and (step.get("with") or {}).get("name") == "ci-infra-overlay-run"]
    for job, i in uploads:
        if not any(".ci-stable-exec" in str(x.get("run", "")) for x in (job.get("steps") or [])[:i] if isinstance(x, dict)):
            return [f"{REUSABLE} uploads ci-infra-overlay-run with no .ci-stable-exec list of its executables before it"]
    if "ref=ci-stable" in steps and "${{ vars.CI_INFRA_PIN }}" in steps and not re.search(
            r"github\.(head_ref|event\.pull_request)|inputs\.", steps):
        return []
    return [f"{REUSABLE} fetches a ref other than ci-stable or vars.CI_INFRA_PIN (a pull request could pick it)"]


def keep_step(path: str, cond: str | None = None) -> str:
    """The mode step the guard wants right after a lay step, as cmux-infra artifact_overlay_steps.py writes it."""
    out = f"      - name: {KEEP}\n"
    if cond:
        out += f"        if: {cond}\n"
    return out + (f"        continue-on-error: true\n        shell: bash\n        env:\n          LAID: \"{path}\"\n"
                  "        run: d=\"$GITHUB_WORKSPACE/$LAID\"; [ ! -f \"$d/.ci-stable-exec\" ] || true\n")


class OverlaySteps(unittest.TestCase):
    def test_every_job_reading_scripts_ci_lays_ci_stable_first(self) -> None:
        reads, bad = readers(), fetch_findings((WORKFLOWS / REUSABLE).read_text())
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            if p.name not in EXEMPT | {REUSABLE}:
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
                     "        with:\n          path: scripts/ci\n" + keep_step("scripts/ci") + "      - run: scripts")
        self.assertEqual(findings("w.yml", laid, {"scripts/ci"}), [])

    def test_the_guard_sees_a_lay_with_no_producer_in_a_called_workflow_with_its_own_triggers(self) -> None:
        wf = f"""on:
  push:
  workflow_call:
    secrets:
      S:
        required: false
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
      - name: "{LAY}"
        uses: actions/download-artifact@x
        with:
          path: scripts/ci
{keep_step("scripts/ci")}      - run: scripts/ci/check.sh
"""
        got = findings("w.yml", wf, {"scripts/ci"})
        self.assertEqual(len(got), 1, got)
        self.assertIn("does not need ci-infra-overlay", got[0])
        fixed = wf.replace("jobs:\n  build:\n", "jobs:\n  ci-infra-overlay:\n    uses: ./.github/workflows/ci-infra-overlay.yml\n"
                           "  build:\n    needs: ci-infra-overlay\n")
        self.assertEqual(findings("w.yml", fixed, {"scripts/ci"}), [])
        only_called = wf.replace("  push:\n", "")
        self.assertEqual(findings("w.yml", only_called, {"scripts/ci"}), [])

    def test_the_guard_sees_a_lay_with_no_mode_step_and_an_upload_with_no_exec_list(self) -> None:
        wf = f"""on:
  workflow_call:
jobs:
  build:
    steps:
      - uses: actions/checkout@abc
      - name: "{LAY}"
        if: runner.os == 'Linux'
        uses: actions/download-artifact@x
        with:
          path: scripts/ci
      - run: scripts/ci/check.sh
"""
        self.assertIn(KEEP, findings("w.yml", wf, {"scripts/ci"})[0])
        fixed = wf.replace("      - run: scripts", keep_step("scripts/ci", "runner.os == 'Linux'") + "      - run: scripts")
        self.assertEqual(findings("w.yml", fixed, {"scripts/ci"}), [])
        dropped = wf.replace("      - run: scripts", keep_step("scripts/ci") + "      - run: scripts")
        self.assertTrue(findings("w.yml", dropped, {"scripts/ci"}), "a mode step that drops the lay's condition")
        text = (WORKFLOWS / REUSABLE).read_text()
        self.assertEqual([f for f in fetch_findings(text) if "ci-stable-exec" in f], [])
        self.assertTrue([f for f in fetch_findings(text.replace(".ci-stable-exec", ".gone")) if "ci-stable-exec" in f])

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
{keep_step("scripts/ci")}      - working-directory: {cwd}
        run: python3 scripts/ci/check.py
"""
                self.assertIn("but lays it at", findings("w.yml", wf, {"scripts/ci"})[0])
                corrected = wf.replace("path: scripts/ci", f"path: {cwd}/scripts/ci").replace(
                    'LAID: "scripts/ci"', f'LAID: "{cwd}/scripts/ci"')
                self.assertEqual(findings("w.yml", corrected, {"scripts/ci"}), [])

    def test_a_step_name_is_not_a_read_and_a_second_tree_needs_its_own_lay(self) -> None:
        """cmux#80357's mint reads .ci-pool-mint/scripts/ci after its own checkout: the lay before it goes there."""
        wf = f"""on: push
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
  build:
    needs: ci-infra-overlay
    steps:
      - uses: actions/checkout@abc
      - name: Stage ci-stable scripts/ci outside the checkout
        uses: actions/download-artifact@x
        with:
          path: ${{{{ runner.temp }}}}/ci-infra-overlay
      - uses: actions/checkout@abc
        with:
          path: .ci-pool-mint
      - name: Mint the CI pool's tokens
        run: python3 .ci-pool-mint/scripts/ci/ci_pool_tokens.py
"""
        got = findings("w.yml", wf, {"scripts/ci"})
        self.assertEqual(len(got), 1, got)
        self.assertIn("Mint the CI pool", got[0])
        lay = (f"      - name: \"{LAY}\"\n        uses: actions/download-artifact@x\n        with:\n"
               "          path: .ci-pool-mint/scripts/ci\n" + keep_step(".ci-pool-mint/scripts/ci"))
        fixed = wf.replace("      - name: Mint", lay + "      - name: Mint")
        self.assertEqual(findings("w.yml", fixed, {"scripts/ci"}), [])


if __name__ == "__main__":
    unittest.main()
