#!/usr/bin/env python3
"""The NIGHTLY's critical-path control jobs take a label no tree job asks for.

Leo, 2026-12-13: "continue improving our ci... make it faster and faster!!!! <15 minute nightlies!!!"

GitHub hands a one-job runner to the oldest queued job whose labels the runner has. The resolve step and the
webview checks before the signer asked for cmux-need-secret-nightly, and the source admission for cmux-need-xl;
cmux-tui artifacts' tree jobs on feat-cmux-next ask for both. On 2026-12-14 the owned scaler minted ten runners in
seven minutes for one resolve job, and tree jobs (select binary targets, the commit manifest writers and checkers)
took every one. These jobs did about one minute of work after a mean wait of two to three minutes, up to ten.
cmux-linux-nightly is the NIGHTLY's own label: the owned scaler serves it first and no tree job names it.
"""
from __future__ import annotations

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

from test_ci_nightly_labels_reserved import LIVE_VARS, _document, _labels, _runs_on_cells, evaluate  # noqa: E402

PATH_LABEL = "cmux-linux-nightly"
PATH_JOBS = ("resolve-nightly-cmux-tui-client", "early-nightly-webviews", "admit-nightly-next-source")
# Workflows whose jobs may name the label: the NIGHTLY and its tip build.
OWNERS = {"nightly.yml", "nightly-pr-build.yml"}


def nightly_next_push(attempt: int = 1) -> dict:
    ctx = {
        "github.repository_owner": "manaflow-ai",
        "github.repository": "manaflow-ai/cmux",
        "github.event_name": "push",
        "github.ref": "refs/heads/nightly-next",
        "github.ref_name": "nightly-next",
        "github.run_attempt": attempt,
        "github.workflow_ref": "manaflow-ai/cmux/.github/workflows/nightly.yml@refs/heads/nightly-next",
        "needs.decide.outputs.track": "nightly-next",
        "needs.decide.outputs.one_job": "true",
        "needs.decide.outputs.rc_dry_run": "false",
        "inputs.nightly_next_loop_retry": "",
    }
    ctx.update({f"vars.{k}": v for k, v in LIVE_VARS.items()})
    return ctx


def labels_of(job: dict, ctx: dict) -> set[str]:
    return {x for cell in _runs_on_cells(job) for item in cell for x in _labels(evaluate(item, ctx)) if x}


def test_the_critical_path_jobs_take_the_nightly_label() -> None:
    jobs = _document("nightly.yml")["jobs"]
    got = {name: labels_of(jobs[name], nightly_next_push()) for name in PATH_JOBS}
    assert got == {name: {PATH_LABEL} for name in PATH_JOBS}, got


def test_no_other_workflow_asks_for_the_nightly_label() -> None:
    line = re.compile(r"^\s*runs-on:.*'" + re.escape(PATH_LABEL) + r"'", re.M)
    found = [p.name for p in sorted((ROOT / ".github" / "workflows").glob("*.y*ml"))
             if p.name not in OWNERS and line.search(p.read_text())]
    assert not found, f"{found} ask for {PATH_LABEL}; a runner minted for the NIGHTLY's path would run their jobs"


def test_the_long_matrix_wait_stays_off_the_path_label() -> None:
    jobs = _document("nightly.yml")["jobs"]
    assert PATH_LABEL not in labels_of(jobs["macos-matrix-dmg"], nightly_next_push())


if __name__ == "__main__":
    test_the_critical_path_jobs_take_the_nightly_label()
    test_no_other_workflow_asks_for_the_nightly_label()
    test_the_long_matrix_wait_stays_off_the_path_label()
    print("ok")
