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
EVENT_RE = re.compile(r"github\.event_name\s*[!=]=\s*'[a-z_]+'")
# A trust gate, not an event gate: `(github.event_name != 'E' || <the actor or head is ours>)` holds on every event for
# a same-repo head or a member, and only keeps a fork's pull request or an outsider's issue off the overlay's token.
TRUST_RE = re.compile(
    r"\(?\s*github\.event_name\s*!=\s*'[a-z_]+'(?:\s*&&\s*github\.event_name\s*!=\s*'[a-z_]+')*\s*\)?\s*\|\|\s*"
    r"(?:github\.event\.pull_request\.head\.repo\.full_name\s*==\s*github\.repository"
    r"|contains\(fromJSON\('[^']*'\),\s*github\.event\.[a-z_]+\.author_association\))")


def event_terms(cond: str) -> list[str]:
    """The `github.event_name` comparisons that gate a lay, past its trust gates."""
    return EVENT_RE.findall(TRUST_RE.sub("true", cond))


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
            if any(not event_terms(cond) or all(e in gate for e in event_terms(cond)) for cond in lays):
                continue
            out.append(f"{name}:{job_name} step {step.get('name')!r} runs scripts/ci/{missing[0]} (only in the "
                       f"ci-stable overlay), but scripts/ci is laid only when {event_terms(lays[0])[0]}")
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
    def test_overlay_only_scripts_run_where_the_overlay_is_laid(self) -> None:
        bad = []
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            bad += findings(p.name, p.read_text(), in_tree)
        for finding in bad:
            with self.subTest(finding=finding):
                self.fail(f"[deterministic guard] RFD 0284 overlay: {finding}; lay scripts/ci on every event the "
                          "step runs on")

    def test_every_workflow_lays_ci_stable_on_every_event_a_reader_runs(self) -> None:
        """A step reads ci-stable's scripts/ci on every event its job runs, even a script cmux's tree still has: the
        tree's copy lags cmux-infra's. cmux-next-fast-gates.yml's compile-ts laid ci-stable only on a dispatch, so on
        a pull request it ran feat-cmux-next's cmux_next_fast_gates.py, which lacked cmux-infra#7575's diagnostic
        compare, and called the base's own TS2322 (newChatEntrance.test.tsx, after cmux#84324) "1 error line(s) the
        base does not have" on cmux#81231 (run 49503642417, 2026-12-15). Every workflow file, not a list of names."""
        bad = []
        for p in sorted(WORKFLOWS.glob("*.y*ml")):
            bad += [b.replace(" (only in the ci-stable overlay)", "")
                    for b in findings(p.name, p.read_text(), lambda rel: False)]
        self.assertEqual(bad, [], "[deterministic guard] RFD 0284 overlay: a step reads scripts/ci on an event its job "
                         "does not lay ci-stable on, so it runs the tree's stale copy; lay scripts/ci on every event")

    def test_a_trust_gate_is_not_an_event_gate(self) -> None:
        wf = f"""on: pull_request_target
jobs:
  j:
    steps:
      - name: "{LAY}"
        if: "${{{{ (github.event_name != 'pull_request_target' || github.event.pull_request.head.repo.full_name == github.repository) && (github.event_name != 'issues' || contains(fromJSON('[\\"OWNER\\"]'), github.event.issue.author_association)) }}}}"
        uses: ./.github/actions/ci-infra-lay
        with:
          path: scripts/ci
      - name: Read
        run: python3 scripts/ci/x.py
"""
        self.assertEqual(findings("w.yml", wf, lambda rel: False), [])
        gated = wf.replace("(github.event_name != 'pull_request_target' || github.event.pull_request.head.repo.full_name == github.repository) && ",
                           "github.event_name == 'push' && ")
        self.assertEqual(len(findings("w.yml", gated, lambda rel: False)), 1)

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
