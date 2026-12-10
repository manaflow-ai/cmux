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
  pick: only ci-stable or vars.CI_INFRA_PIN;
- CI_INFRA_DEPLOY_KEY (or the retired CI_INFRA_READ_TOKEN) in any job but ci-infra-overlay;
- an overlay job whose `if` is not overlay_if() of its workflow (fix: `python3 tests/test_ci_infra_overlay_steps.py
  --write`).

The overlay job runs only when a job that needs it can run. Every caller's overlay was a one-job runner whatever the
event, and most pull request events (labeled, edited, a second synchronize) skip every other job of the run: on
2026-12-10 one PR head (#79197) ran 33 overlay jobs in 31 runs, 23 of those runs skipped every other job, and the
overlay took about 2,000 one-job runner starts an hour (about 80 s each on an owned slot for a 10 s fetch), so
cmux-need-gate queued 1,150 jobs, oldest 34 min, behind the routers and land checks. overlay_if() is the OR of the
`if` of every job that needs the overlay directly, when each has one that reads only the event, inputs and vars
(no needs, steps or status function); otherwise the overlay stays unconditional. A skipped overlay skips only jobs
whose own `if` is false the same event, so no job loses its run; a job that runs anyway (a status function further
down) lays nothing and runs cmux's own scripts/ci, the fork path.
"""
from __future__ import annotations

import json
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
# both run cmux's own copy until RFD 0284 Pass B gives them a route that holds no token there.
# app-pointer-shadow.yml has no overlay job, and adding one would hand the overlay token to one more workflow: its
# pointer job runs cmux's own copy, as it did before this guard saw it.
EXEMPT = {"language-boundaries.yml", "update-homebrew.yml", "nightly.yml", "nightly-sign.yml", "app-ffi-release.yml",
          "app-pointer-shadow.yml"}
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

    # A schedule runs main's copy of the file (cmux#79799, Leo: use checked-in scripts for scheduled workflows): a scheduled
    # workflow with no overlay job reads scripts/ci as checked in at its own checkout, so it needs no ci-stable lay.
    # One that does call the overlay is held to the lay rule like any other.
    on = doc.get("on", doc.get(True)) or {}
    checked_in = isinstance(on, dict) and "schedule" in on and JOB not in jobs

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
            elif job.get("if") != overlay_if(doc):
                out.append(f"{name}:{JOB} if is not overlay_if(): run python3 tests/test_ci_infra_overlay_steps.py --write")
            continue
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
            if tree and not laid and not checked_in and any(r in str(step) for r in reads):
                out.append(f"{name}:{job_name} reads scripts/ci at step {step.get('name')!r} with no lay step since "
                           "its last checkout")
                break
    return out


# An `if` naming these needs a job's result or output, or a context the overlay job does not have.
NOT_EVENT_ONLY = re.compile(r"\b(always|cancelled|failure|success)\s*\(|\b(needs|steps|matrix|env|job|strategy|runner|secrets)\.")


def _needs(job: dict) -> list[str]:
    needs = job.get("needs") or []
    return [needs] if isinstance(needs, str) else list(needs)


def overlay_if(doc: dict) -> str | None:
    """The overlay job's `if`: the OR of its direct dependents' event-only `if`s, or None (always runs)."""
    jobs = {k: j for k, j in (doc.get("jobs") or {}).items() if isinstance(j, dict)}
    direct = [j for n, j in jobs.items() if n != JOB and JOB in _needs(j)]
    if JOB not in jobs or not direct:
        return None
    conds: list[str] = []
    for job in direct:
        cond = job.get("if")
        if not isinstance(cond, str):
            return None
        expr = cond.strip()
        if expr.startswith("${{") and expr.endswith("}}"):
            expr = expr[3:-2].strip()
        if not expr or "${{" in expr or NOT_EVENT_ONLY.search(expr):
            return None
        if expr not in conds:
            conds.append(expr)
    return "${{ " + " || ".join(f"({c})" for c in conds) + " }}"


def write_overlay_ifs() -> list[str]:
    """Set (or drop) each caller's overlay `if` to overlay_if(); returns the files changed."""
    changed = []
    head = re.compile(rf"^  {re.escape(JOB)}:[ \t]*\n", re.M)
    for p in sorted(WORKFLOWS.glob("*.y*ml")):
        if p.name == REUSABLE:
            continue
        text = p.read_text()
        doc = yaml.safe_load(text)
        job = (doc.get("jobs") or {}).get(JOB) if isinstance(doc, dict) else None
        m = head.search(text)
        if not isinstance(job, dict) or not m or job.get("if") == overlay_if(doc):
            continue
        want = overlay_if(doc)
        body = re.sub(r"\A    if: .*\n", "", text[m.end():])
        if want is not None:
            body = f"    if: {json.dumps(want)}\n" + body
        new = text[:m.end()] + body
        if (yaml.safe_load(new).get("jobs") or {}).get(JOB, {}).get("if") != want:
            raise SystemExit(f"{p.name}: the written if does not read back")
        p.write_text(new)
        changed.append(p.name)
    return changed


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


    def test_a_scheduled_file_reads_checked_in_scripts_without_the_overlay(self) -> None:
        reader = """
  j:
    steps:
      - uses: actions/checkout@v6
      - run: python3 scripts/ci/x.py
"""
        overlay = """
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
"""
        scheduled = "on:\n  schedule:\n    - cron: '0 * * * *'\njobs:"
        # main's copy: no overlay job, scripts/ci as checked in
        self.assertEqual(findings("w.yml", scheduled + reader, {"scripts/ci"}), [])
        # the same file reading scripts/ci through the overlay without the lay still fails
        with_overlay = scheduled + overlay + reader.replace("  j:\n", "  j:\n    needs: ci-infra-overlay\n")
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", with_overlay, {"scripts/ci"})))
        # an unscheduled file with no overlay job is not excused
        self.assertTrue(any("no lay step" in f for f in findings("w.yml", "on: push\njobs:" + reader, {"scripts/ci"})))

    def test_the_overlay_runs_only_when_a_dependent_can(self) -> None:
        wf = """on: pull_request
jobs:
  ci-infra-overlay:
    uses: ./.github/workflows/ci-infra-overlay.yml
  a:
    needs: ci-infra-overlay
    if: ${{ github.event.action != 'edited' }}
  b:
    needs: [ci-infra-overlay]
    if: github.event_name == 'push'
"""
        doc = yaml.safe_load(wf)
        self.assertEqual(overlay_if(doc), "${{ (github.event.action != 'edited') || (github.event_name == 'push') }}")
        self.assertEqual(findings("w.yml", wf, {"scripts/ci"}), ["w.yml:ci-infra-overlay if is not overlay_if(): run "
                                                                  "python3 tests/test_ci_infra_overlay_steps.py --write"])
        for odd in ("    if: ${{ !cancelled() }}", "    if: needs.x.outputs.y == '1'", ""):
            text = wf.replace("    if: github.event_name == 'push'", odd)
            self.assertIsNone(overlay_if(yaml.safe_load(text)), odd)


if __name__ == "__main__":
    if sys.argv[1:] == ["--write"]:
        print("\n".join(write_overlay_ifs()))
        raise SystemExit(0)
    unittest.main()
