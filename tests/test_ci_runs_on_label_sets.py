#!/usr/bin/env python3
"""A runs-on that asks for two or more labels names a set one runner carries.

GitHub hands a job only to a runner that carries every label it asks for. Each label can be live while no runner
carries the pair: 2026-12-07/08 `["cmux-linux","cmux-has-docker"]` (cmux-projection-publish.yml) left jobs queued for
hours. The owned Docker runner registers `cmux-has-docker` alone, and the pool that paired it with `cmux-linux` was
stopped. tests/test_ci_runs_on_live_set.py checks each label alone, so it never saw the pair.

A set is accepted when it is in CARRIED (who carries it), or in BASELINE (known dead, shrink only).
A new set goes in CARRIED only with a runner that registers every label of it.
"""
from __future__ import annotations

import json
import re
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

import runs_on_values as rv  # noqa: E402
import workflow_jobs  # noqa: E402

WORKFLOWS = ROOT / ".github" / "workflows"

# label set -> who carries it.
CARRIED: dict[frozenset[str], str] = {
    frozenset({"cmux-linux", "cmux-has-netem"}):
        "owned-elastic-runners netem VM (cmux-ci owned_elastic_runners.py netem_request_allowed, NETEM_POOL_LABELS)",
    frozenset({"cmux-fleet-linux-x64", "cmux-has-netem"}):
        "owned-elastic-runners netem VM (cmux-ci owned_elastic_runners.py netem_request_allowed, NETEM_POOL_LABELS)",
    frozenset({"cmux-mac", "xcode-27.2"}): "owned Mac runners register both (cmux-gh runners --label xcode-27.2)",
    frozenset({"cmux-mac", "cmux-gui-ready"}):
        "the CI controller's GUI-session grant registers both (tests/test_ci_session_label_routing.py GUI_GRANT; "
        "GitHub runners API 2026-12-11: a granted runner online with cmux-mac,cmux-gui-ready)",
}
# cmux-linux plus one size word of .github/runner-vocabulary.json's sizes: cmux-ci owned_elastic_runners.py serves every
# size word (TIER_LABELS in its REQUIRED_LABELS, cmux-ci #532) as one JIT runner per queued job, registered with
# cmux-linux and its size word (cmux#77468 asks {cmux-linux, cmux-l} for the acpmux simulation).
for _size in ("cmux-s", "cmux-m", "cmux-l", "cmux-xl", "cmux-2xl"):
    CARRIED[frozenset({"cmux-linux", _size})] = (
        "owned-elastic-runners size JIT runner (cmux-ci owned_elastic_runners.py TIER_LABELS, cmux-ci #532)")
# Known dead sets: remove a line when its workflow stops asking for it. Nothing new goes here.
BASELINE: dict[frozenset[str], str] = {
    frozenset({"cmux-linux", "cmux-has-docker"}):
        "cmux-projection-publish.yml: moving to cmux-has-docker alone, the dedicated Docker runner's only label",
    frozenset({"cmux-mac", "cmux-mem-16g", "cmux-sim-1", "cmux-size-6c", "xcode-27.2"}):
        "cmux-next-ios-pagedlist-stress.yml: its single labels are already in test_ci_runs_on_live_set's red",
}

LITERAL_LIST = re.compile(r"fromJSON\(\s*'(\[[^']*\])'\s*\)", re.DOTALL)


def value_sets(expression: str) -> list[frozenset[str]]:
    """The literal label lists an expression can yield: the value term of each `||` alternative."""
    found = []
    for alternative in rv.split_top(rv.unwrap(expression), "||"):
        value = rv.conjuncts(alternative)[-1]
        if len(rv.split_top(value, "||")) > 1:
            found += value_sets(value)
            continue
        match = LITERAL_LIST.fullmatch(rv.unwrap(value))
        if not match:
            continue
        try:
            items = json.loads(match.group(1))
        except ValueError:
            continue
        if isinstance(items, list) and all(isinstance(x, str) for x in items):
            found.append(frozenset(x.strip().lower() for x in items if x.strip()))
    return found


def job_sets(runs_on) -> list[frozenset[str]]:
    """Each label set a job's runs-on value can ask for (a YAML list, or a fromJSON list inside an expression)."""
    found = []
    items = runs_on if isinstance(runs_on, list) else [runs_on]
    if isinstance(runs_on, list) and all(isinstance(x, str) and "${{" not in x for x in runs_on):
        found.append(frozenset(x.strip().lower() for x in runs_on if x.strip()))
    for item in items:
        if isinstance(item, str):
            for expression in rv.runs_on_expressions(item):
                found += value_sets(expression)
    return found


def workflow_sets(directory: Path = WORKFLOWS) -> dict[frozenset[str], list[str]]:
    import yaml  # noqa: PLC0415

    out: dict[frozenset[str], list[str]] = {}
    for path in sorted([*directory.glob("*.yml"), *directory.glob("*.yaml")]):
        doc = yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader) or {}
        for job_id, job in ((doc.get("jobs") or {}) if isinstance(doc, dict) else {}).items():
            items = workflow_jobs.runs_on_items(job) if isinstance(job, dict) else []
            if not items:
                continue
            for labels in job_sets(items):
                if len(labels) >= 2:
                    out.setdefault(labels, []).append(f"{path.name} {job_id}")
    return out


def uncarried(found: dict[frozenset[str], list[str]]) -> dict[str, list[str]]:
    return {"+".join(sorted(s)): jobs for s, jobs in found.items() if s not in CARRIED and s not in BASELINE}


class RunsOnLabelSets(unittest.TestCase):
    def test_every_multi_label_runs_on_has_a_carrier(self):
        self.assertEqual(uncarried(workflow_sets()), {},
                         "a runs-on asks for a label set no runner carries; its jobs would queue until cancelled. "
                         "Ask for a set in CARRIED (cmux-has-docker alone for Docker, [cmux-linux, cmux-has-netem] "
                         "for a one-job VM with Docker and netem), or add the set to CARRIED with its carrier")

    def test_the_docker_pair_is_caught(self):
        expression = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || vars.CI_OVERFLOW_LINUX || "
                      "fromJSON('[\"cmux-linux\",\"cmux-has-docker\"]') }}")
        self.assertEqual(job_sets(expression), [frozenset({"cmux-linux", "cmux-has-docker"})])
        self.assertEqual(job_sets(["cmux-linux", "cmux-has-docker"]), [frozenset({"cmux-linux", "cmux-has-docker"})])
        self.assertEqual(uncarried({frozenset({"cmux-linux", "cmux-has-gpu"}): ["x.yml j"]}),
                         {"cmux-has-gpu+cmux-linux": ["x.yml j"]})

    def test_a_condition_list_is_not_a_label_set(self):
        expression = ("${{ contains(fromJSON('[\"push\",\"schedule\"]'), github.event_name) && 'cmux-mac' "
                      "|| 'cmux-linux' }}")
        self.assertEqual(job_sets(expression), [])

    def test_a_carried_set_passes(self):
        self.assertEqual(uncarried({frozenset({"cmux-linux", "cmux-has-netem"}): ["x.yml j"]}), {})


if __name__ == "__main__":
    unittest.main()
