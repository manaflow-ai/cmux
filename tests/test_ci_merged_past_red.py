"""cmux-next-fast-gates.yml's merged-past-red job: a pull request merged before its own gates finished red starts the
post-merge batch at once (2026-11-30: #69330 merged 86 s after opening while its cmux-tui compile ran; the compile went
red 20 min later and the base stayed red about 3.5 h until the batch's window)."""

from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"
GATES = {"fast-gates", "compile-swift", "compile-swift-tests", "compile-rust", "compile-ios-rust", "cargo-locks", "compile-cargo-workspaces",
         "compile-ts"}


def job() -> dict:
    return yaml.safe_load(WORKFLOW.read_text())["jobs"]["merged-past-red"]


def test_watches_every_merge_gate():
    jobs = yaml.safe_load(WORKFLOW.read_text())["jobs"]
    assert set(job()["needs"]) == GATES
    assert GATES <= set(jobs)


def test_runs_only_on_a_failed_feat_cmux_next_pull_request():
    cond = job()["if"]
    for part in ("failure()", "github.event_name == 'pull_request'", "base.ref == 'feat-cmux-next'",
                 "vars.CI_MERGED_PAST_RED"):
        assert part in cond


def test_reads_merged_then_dispatches_the_batch():
    run = job()["steps"][0]["run"]
    assert ".merged" in run
    assert run.index("is_merged\" != true") < run.index("gh workflow run cmux-next-post-merge.yml")
    assert "-f mode=batch" in run
    assert job()["permissions"] == {"actions": "write", "pull-requests": "read"}


def test_no_checkout_of_pull_request_code():
    assert all("uses" not in step for step in job()["steps"])
