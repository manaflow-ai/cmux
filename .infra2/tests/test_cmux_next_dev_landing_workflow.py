#!/usr/bin/env python3
"""The landing compile (cmux-next-dev-landing.yml, split out of cmux-next.yml for its size): every feat-cmux-next landing compiles the DEV Release app at once.

dev-landing-place (scripts/ci/dev_landing_place.py) picks the owned Mac whose cache is nearest,
dev-landing-compile compiles there and records the app under the reuse key the DEV run reads,
and leaves the holder record the next landing's placement reads. These pin the wiring:
landings only, never cancelled, one producer of a landing's DEV app, never Blacksmith macOS.
"""
from __future__ import annotations

import re
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import dev_landing_place as place  # noqa: E402
import dev_release_product_reuse as reuse  # noqa: E402

sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
from cmux_next_step_text import inline_steps, step_run  # noqa: E402


def runner(job) -> str:
    """The job's one runs-on, as written; a matrix nothing resolves, or more than one cell, fails."""
    cells = workflow_jobs.runs_on_cells(job)
    if cells is None or len(cells) != 1:
        raise AssertionError(f"expected one runs-on, got {cells!r}")
    return cells[0]


class WorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        # The landing jobs live in cmux-next-dev-landing.yml; the DEV run's jobs they pair with stay in cmux-next.yml.
        def jobs(name):
            return yaml.load(inline_steps((ROOT / ".github/workflows" / name).read_text()), Loader=yaml.BaseLoader)["jobs"]
        cls.jobs = {**jobs("cmux-next-dev-landing.yml"), **jobs("cmux-next.yml")}

    def test_only_feat_cmux_next_landings_run_it(self):
        condition = self.jobs["dev-landing-place"]["if"]
        self.assertIn("github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next'", condition)
        self.assertIn("vars.CMUX_NEXT_DEV_LANDING_COMPILE", condition)
        self.assertEqual(self.jobs["dev-landing-compile"]["needs"], "dev-landing-place")

    def test_each_landing_compiles_in_its_own_never_cancelled_group(self):
        concurrency = self.jobs["dev-landing-compile"]["concurrency"]
        self.assertIn("github.run_id", concurrency["group"])
        self.assertEqual(concurrency["cancel-in-progress"], "false")
        for job in ("dev-landing-place", "dev-landing-compile"):
            self.assertNotIn("push-head-preflight", str(self.jobs[job].get("needs", "")),
                             "a superseded landing still compiles: it warms the next one")

    def test_runs_on_takes_the_placement_and_no_placement_skips_the_compile(self):
        runs_on = runner(self.jobs["dev-landing-compile"])
        self.assertIn("fromJSON(needs.dev-landing-place.outputs.runs_on)", runs_on)
        self.assertIn("needs.dev-landing-place.outputs.runs_on != ''", self.jobs["dev-landing-compile"]["if"])
        self.assertNotIn("OVERFLOW_LABEL", str(self.jobs["dev-landing-place"]))
        # With no placement at all (the placing job failed), the larger-capacity 6 vCPU label, never 12 vCPU
        # alone: it started nothing from about 02:11Z on 2026-10-28 (tests/test_ci_runs_on_fallback.py).
        self.assertTrue(runs_on.rstrip(" })").endswith("fromJSON(vars.RUNNER_POOLS).macos_26"), runs_on)
        self.assertIn("needs.dev-landing-place.outputs.runner_label", workflow_jobs.resolve(self.jobs["dev-landing-compile"]).env["CMUX_NEXT_RUNNER"])

    def test_the_compile_records_its_app_where_the_dev_run_looks(self):
        job = self.jobs["dev-landing-compile"]
        self.assertIn(job["name"], reuse.PRODUCER_JOBS, "the DEV run's lookup refuses a record of an unknown job")
        steps = {step.get("name"): step for step in job["steps"]}
        self.assertIn("job_input_fingerprint.py dev-release-product", step_run(steps["Look up the DEV Release app compiled on the same inputs"]))
        self.assertEqual(steps["Upload the cmux NEXT DEV Release app"]["with"]["name"],
                         reuse.PRODUCT_PREFIX + "${{ github.sha }}")
        self.assertEqual(steps["Upload the DEV Release app record"]["with"]["name"],
                         reuse.RECORD_PREFIX + "${{ steps.dev-product.outputs.key }}")
        compile_run = steps["Compile the cmux NEXT DEV Release app"]["run"]
        self.assertIn("scripts/cmux-next/compile-dev-release.sh", compile_run)
        # The DEV run's key inputs: the same build settings as cmux-scheme-compile's DEV step.
        dev = {step.get("id"): step for step in self.jobs["cmux-scheme-compile"]["steps"]}["compile-cmux-next-dev-release"]["env"]
        landing = steps["Compile the cmux NEXT DEV Release app"]["env"]
        for key in ("CMUX_NEXT_CONFIGURATION", "CMUX_NEXT_PRODUCT_NAME", "CMUX_NEXT_BUNDLE_ID",
                    "CMUX_NEXT_CODE_SIGN_ENTITLEMENTS", "CMUX_NEXT_AUTH_CALLBACK_SCHEME", "CMUX_NEXT_TUI_MODE",
                    "CMUX_NEXT_BROWSER_DATA_IMPORT", "CMUX_NEXT_COMPILATION_CACHE", "CMUX_NEXT_SWIFT_COMPILATION_MODE"):
            self.assertEqual(landing[key], dev[key], key)

    def test_a_host_build_leaves_the_record_the_picker_reads(self):
        steps = {step.get("name"): step for step in self.jobs["dev-landing-compile"]["steps"]}
        upload = steps["Record this host's cache for the next landing's placement"]
        self.assertEqual(upload["with"]["name"], place.HOLDER_PREFIX + "${{ steps.report.outputs.holder }}")
        self.assertEqual(upload["with"]["overwrite"], "true")
        self.assertIn("scripts/cmux-next/dev-cas-holder.sh", step_run(steps["Report the landing compile"]))
        # The DEV run's host build moves a host's cache too.
        dev = {step.get("name"): step for step in self.jobs["cmux-scheme-compile"]["steps"]}
        self.assertIn("scripts/cmux-next/dev-cas-holder.sh", dev["Record this host's cache for the next landing's placement"]["run"])
        # Its record's commit is the run's head_sha: a same-tree dispatch compiles another commit.
        self.assertIn("inputs.same_tree_sha == '' || inputs.same_tree_sha == github.sha",
                      dev["Record this host's cache for the next landing's placement"]["if"])
        self.assertEqual(dev["Upload this host's cache record"]["with"]["name"],
                         place.HOLDER_PREFIX + "${{ steps.dev-holder.outputs.holder }}")

    def test_a_dev_daily_compile_is_placed_on_the_nearest_cache_first(self):
        job = self.jobs["dev-daily-place"]
        for clause in ("github.event_name == 'workflow_dispatch'", "inputs.dev_daily == true",
                       "github.repository == 'manaflow-ai/cmux'",
                       "vars.CMUX_NEXT_DEV_COMPILE_AFFINITY", "!cancelled()"):
            self.assertIn(clause, job["if"])
        # Every attempt is placed: run 44941204257's rescue re-run (attempt 2, 2026-11-21) skipped placement and fell
        # to the side label's tail behind about 130 PR jobs.
        self.assertNotIn("run_attempt", job["if"])
        place_env = {s.get("id"): s for s in job["steps"]}["place"]["env"]
        self.assertEqual(place_env["NIGHTLY_LABEL"],
                         "${{ vars.CI_DEV_COMPILE_NIGHTLY_RUNNER || 'mac-nightly' }}")
        runs_on = workflow_jobs.single_runs_on(self.jobs["cmux-scheme-compile"])
        self.assertIn("needs.dev-daily-place.outputs.runs_on != '' && fromJSON(needs.dev-daily-place.outputs.runs_on)", runs_on)
        self.assertNotIn("github.run_attempt == 1 && needs.dev-daily-place", runs_on)
        env_runner = workflow_jobs.effective_env(None, self.jobs["cmux-scheme-compile"])["CMUX_NEXT_RUNNER"]
        self.assertNotIn("github.run_attempt == 1 && needs.dev-daily-place", env_runner)
        # Only when the compile runs: its own tree condition, word for word.
        compile_if = self.jobs["cmux-scheme-compile"]["if"]
        # The label guard (tests/test_ci_label_events_skip_full_ci.py) ends every if; the tree comes before it.
        compile_if = compile_if[:compile_if.rindex(") && needs.path_route.outputs.at_land != 'true' && !(github.event_name == 'pull_request'")] + " }}"
        tree = compile_if[compile_if.index("((inputs.same_tree_sha == ''"):].rstrip(" }")[:-2]
        self.assertIn(tree, job["if"])
        # Only a run whose DEV Release app gets built: the Release step's dispatch condition, word for word
        # (feat-cmux-next only, the requested commit only), so a placement never holds a Mac for nothing.
        compile_steps = {s.get("id"): s for s in self.jobs["cmux-scheme-compile"]["steps"]}
        release_if = compile_steps["compile-cmux-next-dev-release"]["if"]
        dispatch = release_if[release_if.index("(github.event_name == 'workflow_dispatch'"):]
        self.assertEqual(dispatch.count("("), dispatch.count(")"), "the Release step's whole dispatch clause")
        for clause in ("github.ref == 'refs/heads/feat-cmux-next'", "inputs.dev_daily_sha == github.sha",
                       "inputs.dev_daily_sha == inputs.same_tree_sha"):
            self.assertIn(clause, dispatch)
        # A job that needs push-head-preflight reads its output only in the job-level form, which a pull request also
        # passes (tests/test_cmux_next_checks_workflow.py); the Release step (push-only since #64544) reads it bare.
        # In a workflow_dispatch run the two are the same condition.
        current = "needs.push-head-preflight.outputs.current == 'true'"
        dispatch = dispatch.replace(current, "(github.event_name == 'pull_request' || " + current + ")")
        self.assertIn(" && " + dispatch + " && " + tree, job["if"])
        require = {s.get("name"): s for s in self.jobs["cmux-scheme-compile"]["steps"]}[
            "Require the requested DEV daily commit"]
        self.assertIn('[[ "$DEV_DAILY_SHA" == "$GITHUB_SHA" ]]', require["run"])
        self.assertIn('[[ "$DEV_DAILY_SHA" == "$SAME_TREE_SHA" ]]', require["run"])
        step = {s.get("id"): s for s in job["steps"]}["place"]
        self.assertEqual(step["continue-on-error"], "true", "a failed placement keeps the compile's route")
        self.assertIn("scripts/ci/dev_landing_place.py", step["run"])
        self.assertIn("FRESH_LABEL", step["env"])
        self.assertNotIn("WAIT_SECONDS", step["env"], "a DEV daily placement never waits")
        self.assertLessEqual(int(job["timeout-minutes"]), 4)
        self.assertIn("inputs.same_tree_sha || inputs.dev_daily_sha", step["env"]["SHA"])
        compile_job = self.jobs["cmux-scheme-compile"]
        self.assertIn("dev-daily-place", compile_job["needs"])
        # dev-daily-place is skipped on every run but a placed DEV daily, and dev-daily-tree-wait whenever the tree
        # is not deferred. A skipped need skips a job only under GitHub's implicit success(), which an `if` with
        # a status function (here !cancelled()) does not get: both jobs must keep one.
        for name in ("cmux-scheme-compile", "dev-daily-place"):
            self.assertIn("!cancelled()", self.jobs[name]["if"], f"{name} must not inherit success() from skipped needs")
        runs_on, label = runner(compile_job), workflow_jobs.resolve(compile_job).env["CMUX_NEXT_RUNNER"]
        pick = "needs.dev-daily-place.outputs.runs_on != '' && fromJSON(needs.dev-daily-place.outputs.runs_on)"
        self.assertIn(pick, runs_on)
        # The label copy is the same expression with the placement's first label for its list.
        self.assertEqual(label, runs_on.replace(pick, "needs.dev-daily-place.outputs.runner_label != '' && "
                                                      "needs.dev-daily-place.outputs.runner_label"))
        self.assertLess(runs_on.index(pick), runs_on.index("needs.macos-placement.outputs.fresh_runner"))
        self.assertLess(runs_on.index("github.event.pull_request.head.repo.full_name != github.repository"),
                        runs_on.index(pick), "a fork never reads it")

    def test_a_push_has_one_producer_of_its_dev_app(self):
        # While the landing compile is on, cmux-scheme-compile builds a push's DEV app only when it is off.
        dev = {step.get("id"): step for step in self.jobs["cmux-scheme-compile"]["steps"]}
        for step_id in ("dev-product", "compile-cmux-next-dev-release"):
            condition = dev[step_id]["if"]
            push_branch = condition[:condition.index("(github.event_name == 'workflow_dispatch'")]
            self.assertIn("github.event_name == 'push'", push_branch)
            # The exact complement of dev-landing-place's condition: one of the two produces.
            self.assertIn("(format('{0}', vars.CMUX_NEXT_DEV_LANDING_COMPILE) == '0' || github.repository != 'manaflow-ai/cmux')",
                          push_branch)
        landing = self.jobs["dev-landing-place"]["if"]
        self.assertIn("github.repository == 'manaflow-ai/cmux'", landing)
        self.assertIn("format('{0}', vars.CMUX_NEXT_DEV_LANDING_COMPILE) != '0'", landing)


# The split (cmux-next-dev-landing.yml out of cmux-next.yml). cmux-next-dev-landing.yml is a part of cmux-next.yml, split out so cmux-next.yml stays under GitHub's workflow size
# limit (tests/test_ci_workflow_file_size.py). It is a second top-level workflow, not a reusable one: a called
# workflow's check runs are named "caller / callee", and the gates match the bare job names.
#
# These keep the split a split: the landing file starts on the same feat-cmux-next pushes with the same env, its jobs
# keep their check names, and no job in either file needs or reads a job of the other, so each file's run graph is
# whole on its own. A job moves to the landing file only with its whole needs component.
WORKFLOWS = ROOT / ".github" / "workflows"
NEXT = WORKFLOWS / "cmux-next.yml"
LANDING = WORKFLOWS / "cmux-next-dev-landing.yml"
# The check-run names the gates and scripts read (scripts/ci/base_red_excuse.py, dev_landing_place.py).
LANDING_NAMES = {
    "dev-landing-place": "cmux NEXT DEV landing placement",
    "dev-landing-compile": "cmux NEXT DEV Release compile (landing)",
}
NEEDS_READ = re.compile(r"\bneeds\.([A-Za-z0-9_-]+)\.")


def load_workflow(path: Path) -> dict:
    # BaseLoader: `on` stays the key "on", and every scalar stays the text written.
    return yaml.load(path.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)


def needs_of(job: dict) -> set[str]:
    value = job.get("needs") or []
    named = {value} if isinstance(value, str) else set(value)
    return named | set(NEEDS_READ.findall(yaml.safe_dump(job)))


class DevLandingSplit(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.next = load_workflow(NEXT)
        cls.landing = load_workflow(LANDING)

    def test_the_landing_jobs_keep_their_check_names(self) -> None:
        jobs = self.landing["jobs"]
        self.assertEqual(set(jobs), set(LANDING_NAMES))
        for job_id, name in LANDING_NAMES.items():
            self.assertEqual(jobs[job_id]["name"], name)

    def test_no_job_is_in_both_files(self) -> None:
        both = set(self.next["jobs"]) & set(self.landing["jobs"])
        self.assertEqual(both, set())

    def test_no_job_needs_or_reads_a_job_of_the_other_file(self) -> None:
        for mine, other in ((self.landing, self.next), (self.next, self.landing)):
            foreign = set(other["jobs"]) - set(mine["jobs"])
            for job_id, job in mine["jobs"].items():
                with self.subTest(job=job_id):
                    self.assertEqual(needs_of(job) & foreign, set())

    def test_it_starts_on_the_same_feat_cmux_next_pushes(self) -> None:
        mine, theirs = self.landing["on"], self.next["on"]
        self.assertEqual(set(mine), {"push"}, "the landing jobs only ever run on a push")
        self.assertEqual(mine["push"]["branches"], ["feat-cmux-next"])
        self.assertIn("feat-cmux-next", theirs["push"]["branches"])
        self.assertEqual(mine["push"].get("paths"), theirs["push"].get("paths"))
        self.assertEqual(mine["push"].get("paths-ignore"), theirs["push"].get("paths-ignore"))

    def test_it_runs_with_the_same_env_and_permissions(self) -> None:
        self.assertEqual(self.landing["env"], self.next["env"])
        self.assertEqual(self.landing["permissions"], self.next["permissions"])

    def test_its_placement_runs_only_on_a_push(self) -> None:
        # Each landing job lays ci-stable scripts/ci itself with .github/actions/ci-infra-lay (RFD 0284).
        jobs = self.landing["jobs"]
        self.assertIn("github.event_name == 'push'", jobs["dev-landing-place"]["if"])



if __name__ == "__main__":
    unittest.main()
