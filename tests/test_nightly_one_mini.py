"""The one-mini nightly mode (vars.CI_NIGHTLY_MINI) stays folded: setting its variables moves no nightly job.

Lawrence, 2026-11-04: "we need to just make nightlies build on a single mac mini". The mode routed every job of
nightly.yml to three labels only the signer Mac's mini carried (vars.CI_NIGHTLY_MINI, vars.CI_NIGHTLY_MINI_BUILDER,
vars.CI_NIGHTLY_SIGN_RUNNER) and skipped the visual gate there. cmux#75070 (CI v2 R5) folded it out of every workflow
expression with the other routing variables set nowhere: no runs-on or job condition reads it, and the nightly routes
as if it were unset (test_nightly_owned_minis_only holds those routes). Only the census step still passes the two
variables to scripts/ci/nightly_runner_preflight.py, and runner_label_policy still refuses any label but the mini's.

The guard is now that the mode stays folded, as strictly as it was held on: a runs-on or job condition that reads the
variables again would bring back half of the mode (2026-11-10: CI_NIGHTLY_MINI named a host-light label and every job
on it sat queued), so every job's route, sampled over events, attempts and picker outputs, is the same with the
variables set as unset, and no expression names them.
"""
from __future__ import annotations

import random
import re
import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from test_nightly_never_blacksmith import JOBS, evaluate, parse_expression, sample  # noqa: E402
from test_nightly_owned_minis_only import NIGHTLY_LINUX  # noqa: E402
import workflow_jobs  # noqa: E402

MINI, BUILDER = "glaeda-nightly-mini", "glaeda-nightly-mini-builder"
MODE = {"vars.CI_NIGHTLY_MINI": MINI, "vars.CI_NIGHTLY_MINI_BUILDER": BUILDER}
OFF = {"vars.CI_NIGHTLY_MINI": "", "vars.CI_NIGHTLY_MINI_BUILDER": ""}
FOLDED = re.compile(r"\bvars\.CI_NIGHTLY_MINI(_BUILDER)?\b")
WORKFLOWS = Path(__file__).resolve().parents[1] / ".github/workflows"

# nightly-tag-permission-probe.yml holds a secret, so it takes the nightly's secret one-job JIT VM under nightly.yml
# (test_nightly_owned_minis_only.NIGHTLY_LINUX) and the repair label under any other caller (a standalone dispatch).
EPHEMERAL = NIGHTLY_LINUX
REPAIR_JIT = "cmux-need-secret-repair"
NIGHTLY_CALLER = "manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/nightly-next"


def resolve(source: str, rng: random.Random, extra: dict | None = None) -> tuple[object, dict]:
    if not source.startswith("${{"):
        return source, {}  # a plain label
    expression = source.removeprefix("${{").removesuffix("}}")
    context = {**sample(expression, rng), **(extra or {})}
    return evaluate(parse_expression(expression), context), context


def mode_failures(jobs: dict, rng: random.Random, tries: int = 200) -> dict[str, object]:
    """Jobs whose runs-on or condition reads the folded variables, or whose route they change."""
    failures: dict[str, object] = {}
    for name, job in jobs.items():
        for key in ("runs-on", "if"):
            if FOLDED.search(str(job.get(key, ""))):
                failures[name] = f"{key} reads the folded one-mini variables"
        if name in failures or job.get("uses"):
            continue
        sources = workflow_jobs.runs_on_cells(job)
        if sources is None:
            failures[name] = "runs-on has a matrix value nothing resolves"
            continue
        for source in sources or []:
            if not source.startswith("${{"):
                continue
            expression = parse_expression(source.removeprefix("${{").removesuffix("}}"))
            for _ in range(tries):
                context = sample(source.removeprefix("${{").removesuffix("}}"), rng)
                on, off = evaluate(expression, {**context, **MODE}), evaluate(expression, {**context, **OFF})
                if on != off:
                    failures[name] = (on, off, {k: v for k, v in context.items() if v and k.startswith(("github", "vars"))})
                    break
    return failures


class NightlyOneMini(unittest.TestCase):
    def test_setting_the_variables_moves_no_job(self) -> None:
        failures = mode_failures(JOBS, random.Random(41900945757))
        self.assertEqual(sorted(failures), [], "\n".join(f"{k}: {v}" for k, v in sorted(failures.items())))

    def test_the_rule_catches_a_job_that_reads_the_mode_again(self) -> None:
        jobs = {
            "routed": {"runs-on": "${{ vars.CI_NIGHTLY_MINI || 'cmux-linux' }}"},
            "built": {"runs-on": "${{ vars.CI_NIGHTLY_MINI_BUILDER != '' && 'glaeda-nightly-mini-builder' || 'cmux-linux' }}"},
            "gated": {"if": "vars.CI_NIGHTLY_MINI == ''", "runs-on": "cmux-linux"},
            "plain": {"runs-on": "${{ github.run_attempt == 1 && 'cmux-need-xl' || 'cmux-linux' }}"},
        }
        self.assertEqual(sorted(mode_failures(jobs, random.Random(7))), ["built", "gated", "routed"])

    def test_the_mode_is_off_without_the_variable(self) -> None:
        # Unset, every job keeps its route: build-nightly-app never asks for the mini's builder label.
        rng = random.Random(7)
        source = workflow_jobs.single_runs_on(JOBS["build-nightly-app"])
        for _ in range(200):
            value, _ = resolve(source, rng, OFF)
            self.assertNotEqual(value, BUILDER)

    def test_the_visual_gate_runs_whatever_the_variable(self) -> None:
        # The gate skipped on the mini while the mode existed; folded, nothing the variable says may skip it.
        condition = str(JOBS["route-visual-gate-nightly"]["if"])
        self.assertTrue(condition)
        self.assertIsNone(FOLDED.search(condition), condition)

    def test_the_tag_permission_probe_keeps_its_ephemeral_runner(self) -> None:
        # It holds GLAEDA_ROUTE_APP_KEY, contents: write and OIDC. It takes a one-job JIT VM (never a reused mini,
        # never GitHub-hosted): the nightly's secret label under nightly.yml, the repair label otherwise.
        text = (WORKFLOWS / "nightly-tag-permission-probe.yml").read_text(encoding="utf-8")
        runs_on = re.findall(r"^\s+runs-on: (.+)$", text, re.M)
        self.assertTrue(runs_on)
        rng = random.Random(3)
        for source in runs_on:
            for caller, label in ((NIGHTLY_CALLER, EPHEMERAL),
                                  ("manaflow-ai/cmux/.github/workflows/nightly-tag-permission-probe.yml@refs/heads/main",
                                   REPAIR_JIT)):
                value, _ = resolve(source.strip(), rng, {"github.workflow_ref": caller})
                self.assertEqual(value, label, (caller, source))

    def test_the_variables_hold_only_the_mini_labels(self) -> None:
        sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
        import runner_label_policy as policy  # noqa: E402
        for name, good in (("CI_NIGHTLY_MINI", MINI), ("CI_NIGHTLY_MINI_BUILDER", BUILDER)):
            for value in ("", good):
                self.assertEqual(policy.drifted_runner_variables({name: value}), [], (name, value))
            for value in ("glaeda-nightly-only-m4pro", "blacksmith-6vcpu-macos-26", "macos-15", "ubuntu-24.04"):
                self.assertTrue(policy.drifted_runner_variables({name: value}), (name, value))


if __name__ == "__main__":
    unittest.main()
