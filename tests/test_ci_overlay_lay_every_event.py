#!/usr/bin/env python3
"""A step that runs a scripts/ci file only cmux-infra's ci-stable overlay carries has that overlay laid on every event
it runs on (RFD 0284).

2026-12-11, cmux#76824 moved the webview shards' "Install headless engines" to scripts/ci/playwright-install.sh, a
file that lives only in cmux-infra's ci-stable scripts/ci. ci-web.yml's react-apps-check-shard laid that overlay over
scripts/ci only on a pull request (its lay step was gated on the same-input receipt's `github.event_name ==
'pull_request'`). On every feat-cmux-next batch run (post-merge, workflow_dispatch) the step failed with "No such file
or directory", Test webviews was skipped, no shard published its results, and for over a day the base had no web push
verdict: the land judge refused every web pull request whose base replay crashed (cmux#81543 at 7488e3e0, 12-12).

This guard refuses, in any workflow, a step that runs `scripts/ci/NAME` where NAME is absent from cmux's own tree and
the only lay steps to scripts/ci before it in its job are gated on `github.event_name` while the step itself is not
gated on the same condition.

It also refuses a `git reset --hard` of the checkout after the lay: it writes the branch's own scripts/ci back, and
every later step runs that stale copy. cmux-tui-build-package.yml did so in "Init ghostty submodule": on 2026-12-24 and
25 its release builds ran an r2-cache.sh older than the laid one, which nested each restored cargo registry in the last.
"""
from __future__ import annotations

import re
import subprocess
import sys
import unittest
from pathlib import Path

try:
    import yaml
except ImportError:
    sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci" / "_vendor"))
    import yaml  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

WORKFLOWS = ROOT / ".github" / "workflows"
LAY = "Lay ci-stable scripts/ci (RFD 0284)"
# A path rooted in the checkout: at a word start, or after `$(git rev-parse --show-toplevel)/`, `${{ ... }}/` or
# `$GITHUB_WORKSPACE/`; never a copy elsewhere such as `.build/node-pin/scripts/ci/`.
SCRIPT_RE = re.compile(r"(?:(?<![^\s\"'=(])|(?<=\)/)|(?<=\}/)|(?<=WORKSPACE/))scripts/ci/([\w./-]+\.(?:sh|py|mjs|cjs|js))")
# A hard reset of the job's own checkout (a `git -C elsewhere` is another tree).
RESET_RE = re.compile(r"^\s*(?:if\s+)?git\s+(?!-C\b)[^\n;&|]*\breset\b[^\n;&|]*--hard\b", re.M)
EVENT_RE = re.compile(r"github\.event_name\s*[!=]=\s*'[a-z_]+'")


def lay_destination(step: dict) -> str | None:
    """The path a lay step writes, or None when the step is not a lay."""
    uses = str(step.get("uses", ""))
    with_args = step.get("with") or {}
    if step.get("name") == LAY or uses.split("@")[0].endswith(".github/actions/ci-infra-lay"):
        return str(with_args.get("path", "")).rstrip("/") if isinstance(with_args, dict) else ""
    return None


def findings(name: str, text: str, exists) -> list[str]:
    doc = _safe_load_yaml(text) or {}
    out = []
    for job_name, job in (doc.get("jobs") or {}).items():
        if not isinstance(job, dict):
            continue
        lays: list[str] = []  # the `if` of each lay to scripts/ci so far in this job ("" when it has none)
        for step in job.get("steps") or []:
            if not isinstance(step, dict):
                continue
            dest = lay_destination(step)
            if dest is not None:
                if dest == "scripts/ci":
                    lays.append(str(step.get("if", "")))
                continue
            run = step.get("run")
            if not isinstance(run, str):
                continue
            body = "\n".join(line for line in run.splitlines() if not line.lstrip().startswith("#"))
            missing = sorted({m for m in SCRIPT_RE.findall(body) if not exists(m)})
            if not missing or not lays:
                continue
            gate = str(step.get("if", ""))
            if any(not EVENT_RE.search(cond) or all(e in gate for e in EVENT_RE.findall(cond)) for cond in lays):
                continue
            out.append(f"{name}:{job_name} step {step.get('name')!r} runs scripts/ci/{missing[0]} (only in the "
                       f"ci-stable overlay), but scripts/ci is laid only when {EVENT_RE.findall(lays[0])[0]}")
    return out


def undone(name: str, text: str) -> list[str]:
    """Steps that hard-reset the checkout after scripts/ci was laid over it, in the same job."""
    doc = _safe_load_yaml(text) or {}
    out = []
    for job_name, job in (doc.get("jobs") or {}).items():
        laid = False
        for step in (job.get("steps") or []) if isinstance(job, dict) else []:
            if not isinstance(step, dict):
                continue
            if lay_destination(step) == "scripts/ci":
                laid = True
            elif laid and RESET_RE.search(str(step.get("run") or "")):
                out.append(f"{name}:{job_name} step {step.get('name')!r} runs `git reset --hard` after scripts/ci was "
                           "laid, so every later step runs the branch's own copy")
    return out


def tracked() -> set[str] | None:
    """cmux's own scripts/ci files (git ls-files), or None without git. The tree on disk is not the answer: a CI job
    or the fleet runner may already have laid the overlay over it."""
    try:
        out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "scripts/ci"], capture_output=True,
                             check=True, timeout=60).stdout.decode()
    except (OSError, subprocess.SubprocessError):
        return None
    return {p[len("scripts/ci/"):] for p in out.split("\0") if p}


def in_tree(rel: str, _files: list = []) -> bool:
    if not _files:
        _files.append(tracked())
    files = _files[0]
    return (ROOT / "scripts" / "ci" / rel).exists() if files is None else rel in files


class OverlayLaidOnEveryEvent(unittest.TestCase):
    def test_cargo_groups_uses_the_guard_from_the_same_overlay(self) -> None:
        workflow = _safe_load_yaml((WORKFLOWS / "cmux-tui-build-package.yml").read_text())
        steps = workflow["jobs"]["build"]["steps"]
        run = next(i for i, step in enumerate(steps) if "bash tests/test_cargo_groups.sh" in step.get("run", ""))
        scripts = [s for s in steps[:run] if lay_destination(s) == "scripts/ci"]
        tests = [s for s in steps[:run] if lay_destination(s) == "tests"]
        self.assertTrue(scripts and tests, "lay both cargo-groups.sh and its test before running the guard")
        self.assertLess(steps.index(scripts[-1]), steps.index(tests[-1]))
        ref = f"steps.{scripts[-1]['id']}.outputs.ref"
        self.assertEqual(tests[-1]["with"]["what"], "tests")
        self.assertEqual(tests[-1]["with"]["pin"], "${{ " + ref + " }}")
        self.assertIn(ref + " != ''", tests[-1].get("if", ""), "keep the checkout pair if the scripts lay failed")

    def test_overlay_only_scripts_run_where_the_overlay_is_laid(self) -> None:
        bad = []
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            bad += findings(p.name, p.read_text(), in_tree)
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"[deterministic guard] RFD 0284 overlay: {finding}; lay scripts/ci on every event the "
                          "step runs on")

    def test_nothing_resets_the_checkout_after_the_lay(self) -> None:
        bad = []
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            bad += undone(p.name, p.read_text())
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"[deterministic guard] RFD 0284 overlay: {finding}; reset before the lay")

    def test_the_guard_sees_a_reset_after_the_lay(self) -> None:
        lay = f"""      - name: "{LAY}"
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
"""
        reset = """      - name: Repair
        run: |
          if [ "${RUNNER_ENVIRONMENT:-}" = self-hosted ]; then
            git reset -q --hard HEAD
          fi
"""
        head = "on: push\njobs:\n  build:\n    steps:\n      - uses: actions/checkout@abc\n"
        self.assertEqual(len(undone("w.yml", head + lay + reset)), 1)
        self.assertEqual(undone("w.yml", head + reset + lay), [])
        self.assertEqual(undone("w.yml", head + lay + reset.replace("git reset", "git -C ghostty reset")), [])
        self.assertEqual(undone("w.yml", head + lay + reset.replace("git reset", "# git reset")), [])

    def test_the_guard_sees_a_pull_request_only_lay(self) -> None:
        wf = f"""on: push
jobs:
  shard:
    steps:
      - uses: actions/checkout@abc
      - name: "{LAY}"
        if: "github.event_name == 'pull_request' && vars.X != '0'"
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - name: Install headless engines
        if: steps.receipt.outputs.hit != 'true'
        run: bash "$(git rev-parse --show-toplevel)/scripts/ci/playwright-install.sh" webkit
"""
        def absent(rel: str) -> bool:
            return rel != "playwright-install.sh"
        self.assertEqual(len(findings("w.yml", wf, absent)), 1)
        self.assertEqual(findings("w.yml", wf, lambda rel: True), [])
        ungated = wf.replace("        if: \"github.event_name == 'pull_request' && vars.X != '0'\"\n", "")
        self.assertEqual(findings("w.yml", ungated, absent), [])
        same_gate = wf.replace("if: steps.receipt.outputs.hit != 'true'",
                               "if: github.event_name == 'pull_request'")
        self.assertEqual(findings("w.yml", same_gate, absent), [])


if __name__ == "__main__":
    unittest.main()
