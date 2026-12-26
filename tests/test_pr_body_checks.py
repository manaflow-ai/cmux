#!/usr/bin/env python3
"""pr-body-checks.yml runs the four description lints in one job, each on the events its own workflow had.

They were pr-capture-check.yml, pr-design-spec-check.yml, pr-perf-section-check.yml and
pr-cloud-backend-check.yml, each with a runner of its own. Each step keeps its old trigger: the capture
check also ran on media-tour label events, the perf check on perf label events, and the design spec and
cloud backend checks on no label event. The three advisory lints are steps of the step table
(ci/steps.toml), run by one workflow step through scripts/ci/ci_steps.py with the event's label; a
step's `labels` say which label events re-run it. The job keeps the pr-capture-check name first, which
cmuxterm-hq's next_autoland (`pr.?capture`) and base_red_watch ("pr-capture-check", before any " (")
read as the PR's own red. Only the capture step can turn the job red.

Run: python3 tests/test_pr_body_checks.py
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))

sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import ci_steps  # noqa: E402
from test_ci_label_events_skip_full_ci import evaluate  # noqa: E402

WORKFLOW = yaml.safe_load((ROOT / ".github/workflows/pr-body-checks.yml").read_text())
JOB = WORKFLOW["jobs"]["body"]
STEPS = {s["name"]: s for s in JOB["steps"]}
TABLE = ci_steps.load()
CAPTURE = "Check the description for a real capture"
ADVISORY = "Run the advisory steps"
DESIGN = "design-spec"
PERF = "perf-section"
CLOUD = "cloud-backend"

CAPTURE_STEP = "capture"

# event -> the checks that run on it. A push runs them in pr-checks.yml's advisory job (CI v2 step 6,
# second cut; tests/test_pr_checks_base_only.py), so this workflow takes only the labels the lints read. A
# description edit starts no run (every lint is advisory; the next push re-lints it).
EVENTS = {
    ("labeled", "media-tour"): {CAPTURE},
    ("unlabeled", "media-tour-mac"): {CAPTURE},
    ("labeled", "perf"): {PERF},
    ("unlabeled", "performance"): {PERF},
    ("labeled", "risk:high"): set(),
}


def runs(expr: str, action: str, label: str | None, listed: bool = True) -> bool:
    text = expr.strip()
    if text.startswith("${{") and text.endswith("}}"):
        text = text[3:-2].strip()
    text = text.replace("!cancelled()", "true")
    text = re.sub(r"steps\.[a-z]+\.outputs\.listed == 'true'", "true" if listed else "false", text)
    text = text.replace("true", "(1 == 1)").replace("false", "(1 == 0)")
    return evaluate(text, {"event_name": "pull_request", "action": action, "label": label})


def advisory_steps(action: str, label: str | None) -> set[str]:
    """The table steps the workflow's advisory step runs for this event: --label is the label of a
    labeled or unlabeled event and empty otherwise."""
    if not runs(STEPS[ADVISORY]["if"], action, label):
        return set()
    flag = label if action in ("labeled", "unlabeled") else None
    # The table's advisory job also holds pr-checks.yml's steps; this workflow names its own with --only.
    only = set(re.search(r'only=\(--only "([^"]+)"\)', STEPS[ADVISORY]["run"]).group(1).split())
    return set(ci_steps.route(TABLE, None, flag).get("advisory", [])) & only


class BodyChecksTests(unittest.TestCase):
    def test_each_check_runs_on_the_events_its_workflow_had(self):
        for (action, label), want in EVENTS.items():
            with self.subTest(action=action, label=label):
                if not runs(JOB["if"], action, label):
                    self.assertEqual(want, set(), "the job skipped an event a check reads")
                    continue
                got = advisory_steps(action, label)
                # The table's capture step on a base that has it; the old workflow step on one that does not.
                self.assertEqual(CAPTURE_STEP in got, runs(STEPS[CAPTURE]["if"], action, label))
                if CAPTURE_STEP in got:
                    got.discard(CAPTURE_STEP)
                    got.add(CAPTURE)
                self.assertEqual(got, want)
        self.assertIn('--label "$LABEL"', STEPS[ADVISORY]["run"])
        self.assertIn("github.event.label.name", STEPS[ADVISORY]["env"]["LABEL"])

    def test_unlisted_paths_skip_the_checks_that_need_them(self):
        # Capture and perf fall back to the files API; design spec and cloud backend skip.
        self.assertTrue(runs(STEPS[CAPTURE]["if"], "synchronize", None, listed=False))
        self.assertIn("gh api --paginate", STEPS[CAPTURE]["run"])
        self.assertIn("gh api --paginate", TABLE.steps[CAPTURE_STEP].run)
        self.assertIn('[ "${CAPTURE_LISTED:-}" != true ]', TABLE.steps[CAPTURE_STEP].run)
        self.assertIn("gh api --paginate", TABLE.steps[PERF].run)
        for name in (DESIGN, CLOUD):
            self.assertIn('if [ "${PATHS_LISTED:-}" != true ]', TABLE.steps[name].run)
        self.assertIn('[ "${TREE_LISTED:-}" != true ]', TABLE.steps[DESIGN].run)
        env = STEPS[ADVISORY]["env"]
        self.assertEqual(env["PATHS_LISTED"], "${{ steps.paths.outputs.listed }}")
        self.assertEqual(env["TREE_LISTED"], "${{ steps.tree.outputs.listed }}")

    def test_only_the_old_capture_step_can_fail_the_job(self):
        self.assertNotIn("continue-on-error", JOB)
        self.assertNotIn("continue-on-error", STEPS[CAPTURE])
        self.assertIs(STEPS[ADVISORY].get("continue-on-error"), True)
        self.assertIn("timeout-minutes", STEPS[ADVISORY])
        # A base whose table has the capture step runs it there, advisory.
        self.assertIn("^\\[step\\.capture\\]", STEPS[CAPTURE]["run"])
        for name in (CAPTURE_STEP, DESIGN, PERF, CLOUD):
            with self.subTest(step=name):
                step = TABLE.steps[name]
                self.assertEqual((step.blocks, step.job, step.klass), (False, "advisory", "idle"))
        for step in JOB["steps"]:
            if step.get("id") in {"paths", "tree", "renames"}:
                self.assertIs(step.get("continue-on-error"), True, step["name"])

    def test_the_perf_fallback_never_rewrites_the_shared_paths(self):
        # The advisory steps run side by side and read paths.txt, so the perf step's files-API
        # fallback writes a file of its own.
        self.assertNotIn('> "$RUNNER_TEMP/paths.txt"', TABLE.steps[PERF].run)

    def test_the_job_keeps_the_capture_check_name(self):
        name = JOB["name"]
        self.assertTrue(name.startswith("pr-capture-check"), name)
        self.assertIn("pr-capture-check", name.split(" (")[0])
        self.assertRegex(name, re.compile(r"pr.?capture", re.I))

    def test_the_checks_run_from_the_base_branch(self):
        checkout = JOB["steps"][0]["with"]
        self.assertEqual(checkout["ref"], "refs/heads/${{ github.event.pull_request.base.ref }}")
        self.assertFalse(checkout["persist-credentials"])
        wanted = {"scripts/ci/pr_capture_check.py", "scripts/cmux-next/media/path_map.py",
                  "scripts/ci/pr_design_spec_check.py", ".github/design-surfaces.json",
                  "scripts/ci/pr_perf_section_check.py", "scripts/ci/pr_cloud_backend_check.py",
                  ".github/cloud-backend-paths.json", "ci/steps.toml", "ci/steps.d/", "scripts/ci/ci_steps.py",
                  # What builds the steps' generated `inputs_from` lists as ci_steps.load reads the table (#68507,
                  # #70777): those lists are built where used, never committed.
                  *ci_steps.BUILT_INPUTS_SPARSE,
                  ".gitmodules",
                  # The token pool the checks read GitHub through, and gh_http's own import.
                  "scripts/ci/ci_pool_tokens.py", "scripts/ci/gh_http.py", "scripts/ci/deadline_http.py",
                  "scripts/ci/gh_budget_wait.sh",
                  # The overflow switch the job reads (#76204, #78543).
                  "scripts/ci/fleet_config.py",
                  # ci_steps.py's static import closure, which tests/test_ci_standalone_files.py --fix writes into
                  # every sparse list that runs it (cmux#80529).
                  "scripts/ci/app_ffi_pin.py", "scripts/ci/cargo_affected.py", "scripts/ci/cmux_next_route.py",
                  "scripts/ci/gh_expressions.py", "scripts/ci/run_python_test_lane.py",
                  "scripts/ci/select_package_tests.py", "scripts/ci/test_execution_registry.py",
                  # ci_steps.py and cmux_next_route.py import these two; the job lays the shared scripts with the third.
                  "scripts/ci/ci_process_tree.py", "scripts/ci/cmux_next_rust_inputs.py",
                  ".github/actions/ci-infra-lay"}
        # The two read maps are built where read (cmux#76175), never committed or checked out.
        self.assertEqual(set(checkout["sparse-checkout"].split()), wanted)

    def test_it_runs_on_drafts_and_the_labels_it_reads(self):
        on = WORKFLOW.get(True, WORKFLOW.get("on"))["pull_request"]
        self.assertEqual(on["branches"], ["feat-cmux-next"])
        self.assertEqual(set(on["types"]), {"labeled", "unlabeled"})
        self.assertNotIn("draft", str(JOB))


if __name__ == "__main__":
    unittest.main()
