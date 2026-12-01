#!/usr/bin/env python3
"""One plan job per push, in shadow (cmuxterm-hq RFD 0217 part 3, RFD 0013 slice 4).

pr-router.yml's route job is the one plan for the workflows pr_router.json lists. scripts/ci/pr_plan_shadow.py reads,
for each head, which pull request workflows still start themselves outside it, and writes that to the route job's
summary without changing what runs. The list of those workflows (pr_plan_outside.json) only shrinks: a new pull
request workflow into feat-cmux-next joins the plan.
"""
from __future__ import annotations

import importlib.util
import json
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

spec = importlib.util.spec_from_file_location("pr_plan_shadow", ROOT / "scripts/ci/pr_plan_shadow.py")
shadow = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shadow)


def workflows(tmp: Path, files: dict[str, str]) -> Path:
    d = tmp / "wf"
    d.mkdir()
    for name, text in files.items():
        (d / name).write_text(text, encoding="utf-8")
    return d


class PlanTest(unittest.TestCase):
    def test_it_reads_github_own_start_rules(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = workflows(Path(tmp), {
                "a.yml": "on:\n  pull_request:\n    paths: ['web/**']\njobs: {}\n",
                "b.yml": "on:\n  pull_request:\n    paths-ignore: ['docs/**']\njobs: {}\n",
                "c.yml": "on:\n  pull_request:\njobs: {}\n",
                "d.yml": "on:\n  pull_request:\n    branches: [main]\njobs: {}\n",
                "e.yml": "on:\n  pull_request:\n    types: [labeled]\njobs: {}\n",
                "f.yml": "on:\n  push:\njobs: {}\n",
                "callee.yml": "on:\n  workflow_call:\n  pull_request:\njobs: {}\n",
                "pr-router.yml": "on:\n  pull_request:\njobs: {}\n",
            })
            reading = shadow.plan(["docs/x.md"], "synchronize", d, plan_callees={"callee.yml"})
            self.assertEqual(reading["outside"], 4)  # a, b, c, e: not d (main only), f, the callee or the plan
            self.assertEqual(reading["started"], ["c.yml"])
            self.assertEqual(reading["unfiltered"], ["c.yml", "e.yml"])
            self.assertEqual(shadow.plan(["web/a.ts"], "synchronize", d, set())["started"],
                             ["a.yml", "b.yml", "c.yml", "callee.yml"])
            self.assertIn("e.yml", shadow.plan(["web/a.ts"], "labeled", d, set())["started"])
            self.assertEqual(len(shadow.plan(None, "opened", d, set())["started"]), 4)  # unknown change: all start

    def test_the_summary_says_it_changes_nothing(self):
        lines = shadow.summary_lines({"outside": 3, "started": ["a.yml"], "unfiltered": [], "files": 1,
                                      "action": "synchronize"})
        self.assertIn("Nothing here changes what runs.", "\n".join(lines))


class CompareTest(unittest.TestCase):
    """`compare` holds the plan against the workflows GitHub actually started at a landed head."""

    def test_agreement_names_misses_and_extras(self):
        self.assertEqual(shadow.agreement({"a.yml"}, {"a.yml"}), {"agree": True, "missed": [], "extra": []})
        self.assertEqual(shadow.agreement({"a.yml", "b.yml"}, {"a.yml", "c.yml"}),
                         {"agree": False, "missed": ["c.yml"], "extra": ["b.yml"]})

    def test_it_reads_the_runs_at_the_head_and_keeps_only_those_outside_the_plan(self):
        runs = {"total_count": 3, "workflow_runs": [
            {"path": ".github/workflows/a.yml"}, {"path": ".github/workflows/pr-router.yml"},
            {"path": ".github/workflows/b.yml@refs/pull/1/merge"}]}
        self.assertEqual(shadow.started_at_head("o/r", "abc", {"a.yml", "b.yml", "c.yml"}, read=lambda _p: runs),
                         {"a.yml", "b.yml"})

        def unread(_path):
            raise OSError("rate limited")

        self.assertIsNone(shadow.started_at_head("o/r", "abc", {"a.yml"}, read=unread))

    def test_a_landed_head_saw_its_push_and_its_merge(self):
        self.assertEqual(shadow.LANDED_HEAD_ACTIONS, ("synchronize", "closed"))

    def test_every_page_of_runs_is_read(self):
        pages = {1: {"total_count": 150, "workflow_runs": [{"created_at": "2026-12-01T05:00:00Z"}] * 100},
                 2: {"total_count": 150, "workflow_runs": [{"created_at": "2026-12-01T01:00:00Z"}] * 50}}
        seen = []

        def read(path):
            page = int(path.rsplit("page=", 1)[1])
            seen.append(page)
            return pages[page]

        runs = shadow.head_runs("o/r", "abc", read)
        self.assertEqual(len(runs), 150)
        self.assertEqual(seen, [1, 2])
        self.assertEqual(min(r["created_at"] for r in runs), "2026-12-01T01:00:00Z")

    def test_only_label_events_while_the_head_was_the_head_count(self):
        events = [{"event": "labeled", "created_at": "2026-12-01T01:00:00Z"},
                  {"event": "unlabeled", "created_at": "2026-12-01T03:00:00Z"},
                  {"event": "closed", "created_at": "2026-12-01T04:00:00Z"}]
        read = lambda _p: events  # noqa: E731
        self.assertEqual(shadow.label_actions_at_head("o/r", "1", "2026-12-01T02:00:00Z", read), ("unlabeled",))
        self.assertEqual(shadow.label_actions_at_head("o/r", "1", "2026-12-01T00:00:00Z", read),
                         ("labeled", "unlabeled"))
        self.assertEqual(shadow.label_actions_at_head("o/r", "1", "2026-12-01T05:00:00Z", read), ())


class StepPlanTest(unittest.TestCase):
    """compare-steps: the step table's route against the steps a `ci/run run` job log shows."""

    def test_a_log_names_the_steps_it_ran_and_those_fail_fast_cut(self):
        log = "\n".join([
            "2026-12-01T05:26:51Z   CI_PR_PIPELINE_LINUX_PR_SCOPE: 1",
            "2026-12-01T05:26:59Z ##[group]setup (linux)",
            "2026-12-01T05:27:02Z ##[group]alpha",
            "2026-12-01T05:27:03Z ##[group]Run actions/upload-artifact@x",
            "2026-12-01T05:27:46Z ##[notice]step beta skipped: blocking step alpha failed (fail-fast)",
            "2026-12-01T05:27:47Z ##[group]not-a-step",
        ])
        ran, scope = shadow.steps_in_log(log, {"alpha", "beta", "gamma"})
        self.assertEqual(ran, {"alpha", "beta"})
        self.assertTrue(scope)
        self.assertFalse(shadow.steps_in_log("##[group]alpha", {"alpha"})[1])

    def test_a_base_red_skip_is_excused_not_a_plan_extra(self):
        names = {"tooling-tests-1", "tooling-tests-2", "alpha"}
        log = "base-red skip: tooling-tests: the base's saved verdict answered (red=True, https://x); no API read"
        self.assertEqual(shadow.excused_in_log(log, names), {"tooling-tests-1", "tooling-tests-2"})
        self.assertEqual(shadow.excused_in_log(log.replace("red=True", "red=False"), names), set())

    def test_the_per_push_step_plan_is_the_tables_route(self):
        import ci_steps

        files = ["scripts/ci/pr_plan_shadow.py"]
        want = sorted(ci_steps.route(ci_steps.load(), files, pr_scope=True, tier="pr").get("linux", []))
        self.assertEqual(shadow.step_plan(files, True), want)
        self.assertIn("none", shadow.step_summary([])[-1])
        self.assertIn("did not load", shadow.step_summary(None)[-1])
        self.assertEqual(shadow.step_summary("absent"), [])

    def test_the_table_at_a_commit_loads(self):
        table = shadow.table_at("HEAD")
        self.assertIn("linux", {s.job for s in table.steps.values()})


class RatchetTest(unittest.TestCase):
    def test_the_workflows_outside_the_plan_only_shrink(self):
        listed = set(json.loads((ROOT / "scripts/ci/pr_plan_outside.json").read_text(encoding="utf-8"))["outside"])
        now = set(shadow.own_starts())
        new = sorted(now - listed)
        self.assertFalse(new, f"{new} start themselves on feat-cmux-next pull requests: add each to "
                              "scripts/ci/pr_router.json as a callee of pr-router.yml (a workflow_call trigger, no "
                              "pull_request one into feat-cmux-next), so the one plan job decides whether it starts")
        gone = sorted(listed - now)
        self.assertFalse(gone, f"{gone} no longer start themselves: remove them from scripts/ci/pr_plan_outside.json")


class WorkflowTest(unittest.TestCase):
    def test_the_route_job_writes_the_shadow_and_never_fails_on_it(self):
        wf = yaml.safe_load((ROOT / ".github/workflows/pr-router.yml").read_text(encoding="utf-8"))
        route = wf["jobs"]["route"]
        sparse = route["steps"][1]["with"]["sparse-checkout"].split()
        for path in ("scripts/ci/pr_plan_shadow.py", "scripts/ci/pr_plan_outside.json", "scripts/ci/_vendor/",
                     "scripts/ci/workflow_paths_cover_inputs.py", "scripts/ci/docs_only_paths.py", ".github/workflows/",
                     "scripts/ci/ci_steps.py", "ci/steps.toml", "ci/steps.d/", "ci/test-reads.txt"):
            self.assertIn(path, sparse)
        step = next(s for s in route["steps"] if "pr_plan_shadow.py plan" in s.get("run", ""))
        self.assertIs(step.get("continue-on-error"), True)
        self.assertIn("vars.CI_PLAN_SHADOW", step["if"])
        self.assertNotIn("id", step)  # no output: nothing reads it


if __name__ == "__main__":
    unittest.main()
