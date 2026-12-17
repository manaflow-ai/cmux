#!/usr/bin/env python3
"""glaeda-* runner labels only shrink: no workflow job's `runs-on` or `workflow_dispatch` choice may add a glaeda-* label.

Leo, 2026-12-15: "Let's more fully deprecate the Glaeda labels. Glaeda should just be for disk cleaning anyways.
We already have the better borgified labels anyways."

This deterministic guard ratchets every workflow under `.github/workflows/`:
- Zero literal `glaeda-*` runner labels in any `runs-on` expression (use canonical `cmux-mac`, `mac-std`, `mac-gui`,
  `mac-ios-sim`, `mac-gateway`, `mac-nightly`, `mac-trusted-signing`, or `cmux-need-*`).
- Zero new `glaeda-*` runner choices in `workflow_dispatch` `inputs.*.options` outside `BASELINE_DISPATCH_CHOICES`,
  which may only shrink as remaining choices migrate.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

import yaml

GUARD = "[deterministic guard]"
PREFIX = "glaeda-"
ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"

# Literal single-quoted or double-quoted glaeda-* runner labels in runs-on expressions.
# Excludes GitHub App / token / mirror identifiers that are not runner labels.
QUOTED_GLAEDA = re.compile(r"['\"](glaeda-[a-z0-9._-]+)['\"]")
NON_RUNNER_GLAEDA = frozenset({
    "glaeda-route",
    "glaeda-token",
    "glaeda-verified",
    "glaeda-repair-pending",
    "glaeda-canonical-root",
    "glaeda-gh",
    "glaeda-nightly-",  # prefix check in startsWith(), not a runner label literal
    "glaeda-side-",
    "glaeda-root-",
    "glaeda-aws-root-",
    "glaeda-trusted-",
    "glaeda-runner-",
})

# Remaining workflow_dispatch runner choices on main; remove an entry when it migrates, never add one.
BASELINE_DISPATCH_CHOICES: frozenset[tuple[str, str, str]] = frozenset()


def runs_on_glaeda_literals(directory: Path = WORKFLOWS) -> dict[str, list[str]]:
    found: dict[str, list[str]] = {}
    for wf in sorted(directory.glob("*.y*ml")):
        doc = yaml.safe_load(wf.read_text(encoding="utf-8")) or {}
        for job_id, job in ((doc or {}).get("jobs") or {}).items():
            if not isinstance(job, dict):
                continue
            runs_on = job.get("runs-on")
            values = [runs_on] if isinstance(runs_on, str) else (runs_on if isinstance(runs_on, list) else [])
            for raw in values:
                if not isinstance(raw, str):
                    continue
                if raw.startswith(PREFIX) and raw not in NON_RUNNER_GLAEDA:
                    found.setdefault(raw, []).append(f"{wf.name} {job_id} runs-on")
                for match in QUOTED_GLAEDA.findall(raw):
                    if match not in NON_RUNNER_GLAEDA and not match.endswith("-"):
                        found.setdefault(match, []).append(f"{wf.name} {job_id} runs-on")
    return {k: sorted(set(v)) for k, v in found.items()}


def dispatch_glaeda_choices(directory: Path = WORKFLOWS) -> set[tuple[str, str, str]]:
    found: set[tuple[str, str, str]] = set()
    for wf in sorted(directory.glob("*.y*ml")):
        doc = yaml.safe_load(wf.read_text(encoding="utf-8")) or {}
        on_block = doc.get("on") or doc.get(True) or {}
        if not isinstance(on_block, dict):
            continue
        dispatch = on_block.get("workflow_dispatch")
        if not isinstance(dispatch, dict):
            continue
        for inp_name, spec in (dispatch.get("inputs") or {}).items():
            if not isinstance(spec, dict):
                continue
            for opt in spec.get("options") or []:
                if isinstance(opt, str) and opt.startswith(PREFIX):
                    found.add((wf.name, str(inp_name), opt))
    return found


class GlaedaLabelRatchetMain(unittest.TestCase):
    def test_no_glaeda_runner_label_literal_in_runs_on(self) -> None:
        hits = runs_on_glaeda_literals()
        self.assertEqual(
            hits,
            {},
            f"{GUARD} workflow runs-on names retired glaeda-* runner label(s): {hits}; "
            "use canonical Mac/Linux capability labels instead",
        )

    def test_no_new_glaeda_label_in_workflow_dispatch_choices(self) -> None:
        found = dispatch_glaeda_choices()
        added = sorted(found - BASELINE_DISPATCH_CHOICES)
        self.assertEqual(
            added,
            [],
            f"{GUARD} new workflow_dispatch glaeda-* runner choice(s): {added}; "
            "offer canonical labels (mac-std, cmux-mac) instead",
        )

    def test_dispatch_baseline_only_shrinks(self) -> None:
        found = dispatch_glaeda_choices()
        stale = sorted(BASELINE_DISPATCH_CHOICES - found)
        self.assertEqual(
            stale,
            [],
            f"{GUARD} retired choice(s) {stale} are gone from workflows: remove them from BASELINE_DISPATCH_CHOICES",
        )

    def test_ratchet_catches_literal_runs_on_and_dispatch_choice(self) -> None:
        import tempfile
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            (d / "bad.yml").write_text(
                "on:\n"
                "  workflow_dispatch:\n"
                "    inputs:\n"
                "      runner:\n"
                "        type: choice\n"
                "        options:\n"
                "          - glaeda-new-label\n"
                "jobs:\n"
                "  j:\n"
                "    runs-on: ${{ vars.X || 'glaeda-nightly-only-m4pro' }}\n"
                "    steps: []\n",
                encoding="utf-8",
            )
            self.assertEqual(
                runs_on_glaeda_literals(d),
                {"glaeda-nightly-only-m4pro": ["bad.yml j runs-on"]},
            )
            self.assertEqual(
                dispatch_glaeda_choices(d),
                {("bad.yml", "runner", "glaeda-new-label")},
            )


class GlaedaRepoVariableDetector(unittest.TestCase):
    """The live side of the ratchet: ci-repo-variables.yml runs check_repo_variables.py every 15 minutes on toJSON(vars)."""

    @staticmethod
    def check(variables):
        import json
        import sys as _sys
        _sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import check_repo_variables as crv
        return crv.glaeda_variable_problems({crv.ALL_VARIABLES_ENV: json.dumps(variables)})

    def test_a_glaeda_label_in_a_variable_turns_red(self):
        found = self.check({"CI_NIGHTLY_TRUSTED_RUNNER": "cmux-runner-test-host-1-glaeda",
                            "CI_OWNED_POOL_SLOTS": "glaeda-std-xcode-27.2=2", "CI_FLEET_GATES": '{"glaeda-class-std":1}'})
        self.assertEqual(len(found), 1, found)
        self.assertIn("CI_OWNED_POOL_SLOTS", found[0])

    def test_runner_and_host_names_and_plain_words_are_not_labels(self):
        self.assertEqual(self.check({"CI_SEED_KEEP_LOCAL_RUNNERS": "test-host-1-glaeda test-host-1-glaeda-1",
                                     "CI_SEED_TRUSTED_POOL": "mac-trusted-std", "GLAEDA_ROUTE_APP_ID": "5067688",
                                     "CI_FLEET_GATES": '{"glaeda-class-std":1}'}), [])

    def test_a_plain_baseline_variable_asks_to_leave_the_baseline(self):
        found = self.check({"CI_FLEET_GATES": '{"mac-std":1}'})
        self.assertEqual(len(found), 1, found)
        self.assertIn("GLAEDA_VARIABLE_BASELINE", found[0])


if __name__ == "__main__":
    unittest.main()
