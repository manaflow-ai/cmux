#!/usr/bin/env python3
"""The NIGHTLY's Linux jobs never ask for a bulk label alone.

Leo: "packing shouldn't even be an issue if we have smart labels + smart scheduler".
GitHub gives a one-job runner any queued job whose labels it has. A runner the owned
hosts' scaler started for a NIGHTLY job on plain cmux-linux was taken by the ~1,000
bulk jobs queued on that label (2026-12-06: a unit started for "sign this commit's
Linux release file" ran "Python 3.9"), so the NIGHTLY job waited behind the backlog.
Its jobs take cmux-need-secret-nightly instead, which only the NIGHTLY's jobs name
(test_ci_nightly_labels_reserved keeps pull requests and the merge queue off it).

This evaluates every job's runs-on in the NIGHTLY's runs (the scaler's nightly_run:
nightly.yml, the nightly-next tick and feed watch, the workflows that run on nightly-next, cmux-tui
artifacts and the machine channel on feat-cmux-next) under push, schedule and
dispatch, attempts 1-3. None may use a generic Linux or Docker-only runner selector.
"""
from __future__ import annotations

import itertools
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

from test_ci_nightly_labels_reserved import (  # noqa: E402
    LIVE_VARS, Unevaluable, _document, _labels, _runs_on_cells, evaluate, triggers)

BULK = {"cmux-linux", "cmux-has-docker", "cmux-has-netem", "self-hosted", "linux", "x64"}
BULK_SELECTORS = {"cmux-linux", "cmux-has-docker"}
# (workflow, refs its NIGHTLY runs are on)
NIGHTLY_RUNS = {
    "nightly.yml": ("refs/heads/main", "refs/heads/nightly-next"),
    "nightly-next-tick.yml": ("refs/heads/feat-cmux-next", "refs/heads/nightly-next"),
    "nightly-next-feed-watch.yml": ("refs/heads/feat-cmux-next",),
    "cmux-next-iphone-clips.yml": ("refs/heads/nightly-next",),
    "cmux-tui-artifacts.yml": ("refs/heads/feat-cmux-next", "refs/heads/nightly-next"),
    "cmux-machine-channel.yml": ("refs/heads/feat-cmux-next",),
    # Runs on nightly-next are the NIGHTLY's too (the scaler's nightly_run: any run on nightly-next); on 2026-12-07
    # these took plain cmux-linux there and queued up to 26 min (nightly-next-health judge, the media publish).
    "cmux-next-media.yml": ("refs/heads/nightly-next",),
    "nightly-next-health.yml": ("refs/heads/nightly-next",),
    "cmux-next-web-bundle-publish.yml": ("refs/heads/nightly-next",),
    "cmux-next-quality-report.yml": ("refs/heads/nightly-next",),
    "nightly-next-rollback-drill.yml": ("refs/heads/nightly-next",),
    "whats-new-gallery.yml": ("refs/heads/nightly-next",),
    "cmux-tui-team-signed.yml": ("refs/heads/nightly-next",),
    "nightly-speed.yml": ("refs/heads/nightly-next",),
}


def contexts(workflow: str, ref: str):
    events = triggers(_document(workflow)) & {"push", "schedule", "workflow_dispatch", "workflow_call"}
    for event, attempt in itertools.product(sorted(events), (1, 2, 3)):
        context = {
            "github.repository_owner": "manaflow-ai",
            "github.repository": "manaflow-ai/cmux",
            "github.event_name": "push" if event == "workflow_call" else event,
            "github.ref": ref,
            "github.ref_name": ref.rsplit("/", 1)[-1],
            "github.run_attempt": attempt,
            "github.workflow_ref": f"manaflow-ai/cmux/.github/workflows/{workflow}@{ref}",
        }
        context.update({f"vars.{k}": v for k, v in LIVE_VARS.items()})
        yield context


def findings() -> list[str]:
    out = []
    for workflow, refs in NIGHTLY_RUNS.items():
        jobs = _document(workflow).get("jobs") or {}
        for (name, job), ref in itertools.product(jobs.items(), refs):
            if not isinstance(job, dict) or "runs-on" not in job:
                continue
            for cell in _runs_on_cells(job):
                for context in contexts(workflow, ref):
                    try:
                        labels = {x for item in cell for x in _labels(evaluate(item, context)) if x}
                    except Unevaluable:
                        continue
                    if labels <= BULK and labels & BULK_SELECTORS:
                        out.append(f"{workflow} jobs.{name} on {ref} ({context['github.event_name']}, attempt "
                                   f"{context['github.run_attempt']}) -> {sorted(labels)}")
    return out


def test_nightly_jobs_take_their_own_label() -> None:
    found = findings()
    assert not found, "\n".join(found[:20])


def test_detector_sees_a_bulk_nightly_job() -> None:
    ctx = next(contexts("nightly.yml", "refs/heads/main"))
    ctx["github.run_attempt"] = 2
    for selector in ("cmux-linux", "cmux-has-docker"):
        job = {"runs-on": "${{ github.run_attempt == 1 && 'cmux-need-xl' || '" + selector + "' }}"}
        labels = {x for item in _runs_on_cells(job) for x in item for x in _labels(evaluate(x, ctx))}
        assert labels == {selector}


if __name__ == "__main__":
    test_detector_sees_a_bulk_nightly_job()
    test_nightly_jobs_take_their_own_label()
    print("ok")
