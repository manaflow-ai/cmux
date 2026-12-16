"""A sharded check 'X K of N' is judged against the base's same leg, and the job X that only reports those legs is a
rollup, judged by them, never by its own name.

2026-12-14 03:41Z: land-judge refused manaflow-ai/cmux-infra#7607 at ea4b1eaf as own_red: base_red_excuse.py exited 0
but "never named 'lints 1 of 4' as excused (it said: excused 'lints': main run 49206108121 at 112a9bab1e ...)". Run
49204540386's leg 'lints 1 of 4' failed test_reach_loopback_banner.py; main's leg 1 passed, and main's 'lints' was red
for leg 4's test_review_bar.py and test_machines_path_class.py. ci.yml's 'lints' job only reports
`needs.lints-shard.result`, so its failed step read the same on both sides for unrelated reds, and it was excused as
main's. cmux-infra named no rollups (OTHER_REPO_ROLLUPS), and the leg name 'lints ${{ matrix.shard }} of 4' was a shape
_check_matcher refused. Handbook: cmuxterm-hq docs/handbook/sharded-check-vs-parent-name-verdict.md."""
import copy
import json
import os
import re
import sys
import unittest
import unittest.mock
from pathlib import Path

# Self-contained: test_base_red_excuse.py reads fixtures that live in manaflow-ai/cmux's tree, not in this one.
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts/ci"))
os.environ["CMUX_GLAEDA_GH"] = ""  # a host's own cmux-gh keeps real job logs (glaeda_log): this reads its fakes only
os.environ["BASE_RED_EXCUSE_FIXTURE_SHA"] = "1"  # HEAD is a placeholder the fakes answer for
import base_red_excuse as excuse  # noqa: E402

INFRA = "manaflow-ai/cmux-infra"
LEG = "lints 1 of 4"
REPORT_STEP = "every leg of the whole-tree sweep passed (lints-shard)"
# cmux-infra's .github/workflows/ci.yml, its lints jobs as of 096b2af3 (steps cut to the ones that matter here).
CI_YML = """
on: {pull_request: {}, push: {branches: [main]}}
jobs:
  tests: {name: tests, runs-on: x, steps: []}
  lints-shard:
    name: lints ${{ matrix.shard }} of 4
    runs-on: x
    strategy:
      fail-fast: false
      matrix:
        shard: [1, 2, 3, 4]
    steps:
      - name: every whole-tree lint over the whole tree (tools/ws_check_lints.py --whole-tree)
        run: python3 tools/ws_check_lints.py --whole-tree --shard "${{ matrix.shard }}/4"
  lints:
    needs: [lints-shard]
    if: ${{ !cancelled() }}
    runs-on: x
    steps:
      - name: every leg of the whole-tree sweep passed (lints-shard)
        env:
          RESULT: ${{ needs.lints-shard.result }}
        run: test "$RESULT" = success
  own-reds:
    needs: [tests, lints-shard]
    runs-on: x
    steps: []
"""


HEAD = "a" * 40
BASE_SHA = "b" * 40
TEST_STEP = "every whole-tree lint over the whole tree (tools/ws_check_lints.py --whole-tree)"
# What an agent host's gh shim answers a contents API read with.
SOURCE_REFUSAL = "GitHub evidence request failed: cmux-gh: reading source through the GitHub API"


def setUpModule():
    # Another repo's files are read with git first (a network fetch), and the fleet's compile receipt is a network
    # read: here both come from the fakes only, and no base job list is kept on disk.
    for patch in (unittest.mock.patch.object(excuse, "git_text", lambda repo, ref, path, **_: None, create=True),
                  unittest.mock.patch.object(excuse, "compile_receipt", lambda repo, sha: None),
                  unittest.mock.patch.dict(os.environ, {"BASE_RED_EXCUSE_JOBS_CACHE": "off"})):
        patch.start()
        unittest.addModuleCleanup(patch.stop)


def log(job, step, *lines):
    return "\n".join(f"{job}\t{step}\t2026-12-14T03:10:37.8032610Z {line}" for line in lines)


def failed_job(job_id, run_id, sha, name, step=TEST_STEP):
    return {"id": job_id, "run_id": run_id, "head_sha": sha, "name": name, "status": "completed",
            "conclusion": "failure", "steps": [
                {"name": "Set up job", "status": "completed", "conclusion": "success"},
                {"name": step, "status": "completed", "conclusion": "failure"}]}


def framed(job, text):
    """TEXT as the job-log endpoint serves it for JOB (test_base_red_excuse.frame_legacy): every line printed by the
    job's failed step (its last when none failed), each other step opening with its own `Run` line, the times set on
    JOB's steps in place."""
    steps = [step for step in job.get("steps") or [] if step.get("conclusion") != "skipped"]
    steps.append({"name": "Complete job", "status": "completed", "conclusion": "success"})
    job["steps"] = steps
    owner = next((n for n, step in enumerate(steps) if step.get("conclusion") not in ("success", None)),
                 len(steps) - 2)
    out, own = [], [line for line in excuse.lines_of(text) if line]
    for n, step in enumerate(steps):
        step.update(number=n + 1, started_at=f"2026-12-14T03:{10 + n:02d}:00Z",
                    completed_at=f"2026-12-14T03:{10 + n:02d}:30Z")
        stamp = f"2026-12-14T03:{10 + n:02d}:10.0000000Z "
        if n == len(steps) - 1:
            break
        out.append(stamp + (f"##[group]Run fixture-step-{n}" if n else "fixture: set up job"))
        if n == owner:
            out += [stamp + line for line in own]
    return "\n".join(out)


def report_job(job_id, run_id, sha):
    return {"id": job_id, "run_id": run_id, "head_sha": sha, "name": "lints", "status": "completed",
            "conclusion": "failure", "steps": [{"name": "Set up job", "status": "completed", "conclusion": "success"},
                                               {"name": REPORT_STEP, "status": "completed", "conclusion": "failure"}]}


def lint_red(name, *files):
    return log(name, TEST_STEP, *(f"##[error]{file}: Case.test_it" for file in files),
                 f"##[error]ws-check lints: {len(files)} failed in 183 s: {', '.join(files)}")


class InfraGitHub:
    """cmux-infra#7607's shape: head run 10 red on leg 1 and on 'lints'; main's run 20 red on leg 4 and on 'lints',
    green on leg 1. Its ci.yml at main is served as a blob (GraphQL); a contents API read is refused, as the gh shim
    on an agent host refuses it. One workflow (7), one attempt per run."""

    def __init__(self, base_leg_1="success"):
        self.files = {"ci.yml": CI_YML}
        self.base_runs = [{"id": 20, "event": "push", "head_branch": "main", "status": "completed",
                           "conclusion": "failure", "head_sha": BASE_SHA}]
        self.jobs = {1: failed_job(1, 10, HEAD, name=LEG),
                     2: dict(failed_job(2, 20, BASE_SHA, name=LEG), conclusion=base_leg_1),
                     3: report_job(3, 10, HEAD),
                     4: failed_job(4, 20, BASE_SHA, name="lints 4 of 4"),
                     5: report_job(5, 20, BASE_SHA)}
        if base_leg_1 == "success":
            for step in self.jobs[2]["steps"]:
                step["conclusion"] = "success"
        said = "##[error]whole-tree lints::a lints leg ended failure"
        self.logs = {1: lint_red(LEG, "test_reach_loopback_banner.py"),
                     2: (lint_red(LEG, "test_reach_loopback_banner.py") if base_leg_1 == "failure"
                         else log(LEG, TEST_STEP, "ws-check lints: every suite passed")),
                     3: log("lints", REPORT_STEP, said), 5: log("lints", REPORT_STEP, said),
                     4: lint_red("lints 4 of 4", "test_review_bar.py", "test_machines_path_class.py")}

    def blob(self, repo, ref, path):
        assert (repo, ref) == (INFRA, "main"), (repo, ref)
        file = path.removeprefix(".github/workflows/")
        if file not in self.files:
            raise excuse.Refused(f"{repo}@{ref}: {path} is not a text file GitHub served")
        return self.files[file]

    def json(self, route, *, paginate=False):
        if "/contents/" in route or "/git/blobs/" in route or "/git/trees/" in route:
            raise excuse.Refused(SOURCE_REFUSAL)
        assert route.startswith(f"repos/{INFRA}"), route
        if f"/compare/main...{HEAD}" in route:
            return {"merge_base_commit": {"sha": BASE_SHA}, "files": []}
        if f"/compare/{BASE_SHA}..." in route:
            return {"status": "ahead"}
        if "/actions/runs/" in route and route.endswith(("/jobs?filter=latest&per_page=100",
                                                         "/jobs?filter=all&per_page=100")):
            run = int(route.split("/actions/runs/", 1)[1].split("/", 1)[0])
            return [{"jobs": [copy.deepcopy(job) for job in self.jobs.values() if job["run_id"] == run]}]
        if "/actions/workflows/7/runs?" in route:
            assert "branch=main" in route, route
            return {"workflow_runs": copy.deepcopy(self.base_runs)}
        if route.endswith(f"commits/{HEAD}/check-runs?filter=all&per_page=100"):
            return [{"check_runs": [{"id": job["id"], "name": job["name"], "status": job["status"],
                                     "conclusion": job["conclusion"], "app": {"slug": "github-actions"},
                                     "details_url": f"https://github.com/{INFRA}/actions/runs/{job['run_id']}"
                                                    f"/job/{job['id']}"}
                                    for job in self.jobs.values() if job["head_sha"] == HEAD]}]
        if "/actions/jobs/" in route:
            return copy.deepcopy(self.jobs[int(route.rsplit("/", 1)[1])])
        if re.search(r"/check-runs/\d+/annotations$", route):
            return []
        if route.endswith("/annotations?per_page=100"):
            text = self.logs.get(int(route.split("/check-runs/", 1)[1].split("/", 1)[0])) or ""
            notes = [{"annotation_level": "failure", "message": line.removeprefix("##[error]")}
                     for line in excuse.lines_of(text) if line.startswith("##[error]")]
            return [notes] if paginate else notes
        if "/actions/runs?head_sha=" in route:
            sha = route.split("head_sha=", 1)[1].split("&", 1)[0]
            runs = [{"id": run, "workflow_id": 7, "head_sha": sha}
                    for run in sorted({job["run_id"] for job in self.jobs.values() if job["head_sha"] == sha})]
            return [{"total_count": len(runs), "workflow_runs": runs}]
        if "/actions/runs/" in route:
            return {"id": int(route.rsplit("/", 1)[1]), "workflow_id": 7}
        if route == f"repos/{INFRA}":
            return {}
        raise AssertionError(route)

    def run(self, args):
        # The PR's changed files (pr_paths over GraphQL, when no mirror answers): one file, none a lint names.
        assert args[:2] == ["api", "graphql"], args
        return json.dumps({"data": {"repository": {"object": {"associatedPullRequests": {"nodes": [{
            "number": 7607, "baseRefName": "main", "baseRefOid": BASE_SHA, "headRefOid": HEAD, "changedFiles": 1,
            "files": {"nodes": [{"path": "tools/reach.py"}], "pageInfo": {"hasNextPage": False}}}]}}}}})

    def log(self, repo, job):
        return framed(job, self.logs[job["id"]])


class ShardedLegsAndTheirReport(unittest.TestCase):
    def setUp(self):
        patch = unittest.mock.patch.object(excuse, "_REPO_ROLLUPS", {})
        patch.start()
        self.addCleanup(patch.stop)

    def judge(self, gh, runs=(10,), checks=()):
        return excuse.judge(INFRA, "main", HEAD, list(runs), gh, checks=list(checks))

    def test_7607_the_report_job_is_not_excused_by_mains_report_of_another_legs_red(self):
        # The false excuse: 'lints' alone, asked about by name, read main's 'lints' red (leg 4's) as the same red.
        with self.assertRaises(excuse.Refused) as refused:
            self.judge(InfraGitHub(), runs=(), checks=["lints"])
        self.assertIn(LEG, str(refused.exception))
        self.assertNotIn("excused 'lints'", str(refused.exception))

    def test_7607_a_leg_red_that_mains_same_leg_does_not_have_is_refused(self):
        # Main's leg 1 passed: the PR's leg 1 red is its own, whatever main's other legs and its report job show.
        with self.assertRaises(excuse.Refused) as refused:
            self.judge(InfraGitHub())
        self.assertIn(LEG, str(refused.exception))
        self.assertNotIn("excused 'lints'", str(refused.exception))

    def test_a_leg_red_mains_same_leg_shares_excuses_the_leg_and_its_report(self):
        audit = self.judge(InfraGitHub(base_leg_1="failure"))
        leg = [line for line in audit if line.startswith(f"excused '{LEG}'")]
        report = [line for line in audit if line.startswith("excused 'lints'")]
        self.assertEqual(len(leg), 1, audit)
        self.assertEqual(len(report), 1, audit)
        self.assertIn(f"'{LEG}'", report[0])

    def test_the_lints_rollup_is_derived_from_ci_yml(self):
        excuse.load_rollups(INFRA, "main", InfraGitHub())
        lints = excuse.rollups(INFRA)["run"]["lints"]
        self.assertEqual(lints["under"], {"lints-shard": {"exact": [f"lints {k} of 4" for k in range(1, 5)],
                                                          "prefixes": []}})
        self.assertEqual(lints["reports"], [REPORT_STEP])
        self.assertTrue(excuse.is_aggregate("lints", INFRA))
        self.assertFalse(excuse.is_aggregate("own-reds", INFRA))


class InfixMatrixName(unittest.TestCase):
    JOB = {"name": "lints ${{ matrix.shard }} of 4", "runs-on": "x", "steps": [],
           "strategy": {"matrix": {"shard": [1, 2, 3, 4]}}}

    def test_each_fixed_value_is_one_exact_name(self):
        self.assertEqual(excuse._check_matcher("lints-shard", self.JOB, "ci.yml"),
                         {"exact": ["lints 1 of 4", "lints 2 of 4", "lints 3 of 4", "lints 4 of 4"], "prefixes": []})
        rows = dict(self.JOB, strategy={"matrix": {"include": [{"shard": "a"}, {"shard": "b"}]}})
        self.assertEqual(excuse._check_matcher("lints-shard", rows, "ci.yml")["exact"], ["lints a of 4", "lints b of 4"])

    def test_a_computed_or_other_key_is_refused_never_a_prefix(self):
        for why, bad in {
            "computed": dict(self.JOB, strategy={"matrix": {"shard": "${{ fromJSON(x) }}"}}),
            "computed include": dict(self.JOB, strategy={"matrix": {"include": "${{ fromJSON(x) }}"}}),
            "another key": dict(self.JOB, strategy={"matrix": {"part": [1, 2]}}),
            "a called workflow": dict(self.JOB, uses="./.github/workflows/x.yml"),
        }.items():
            with self.subTest(why), self.assertRaisesRegex(excuse.Refused, "not one matrix key over fixed values"):
                excuse._check_matcher("lints-shard", bad, "ci.yml")

    def test_the_old_shapes_are_unchanged(self):
        web = {"name": "Web tests (${{ matrix.shard }})", "runs-on": "x", "steps": [],
               "strategy": {"matrix": {"shard": [1, 2]}}}
        self.assertEqual(excuse._check_matcher("web", web, "ci-web.yml")["exact"], ["Web tests (1)", "Web tests (2)"])
        tail = {"name": "deploy / ${{ inputs.env }}", "runs-on": "x", "steps": []}
        self.assertEqual(excuse._check_matcher("deploy", tail, "x.yml"), {"exact": [], "prefixes": ["deploy / "]})


class ThisRepositorysCiYml(unittest.TestCase):
    """The contract read from cmux-infra's own ci.yml, when this test runs in cmux-infra (not in a copy without it)."""

    def test_its_lints_rollup_names_every_leg(self):
        path = Path(__file__).resolve().parents[2] / ".github/workflows/ci.yml"
        if not path.is_file() or "lints-shard:" not in path.read_text(encoding="utf-8"):
            self.skipTest("not cmux-infra's tree")
        contract = excuse.derive_rollups(run=excuse.OTHER_REPO_ROLLUPS[INFRA]["run"], routed=(),
                                         read=lambda file: (path.parent / file).read_text(encoding="utf-8"))
        under = contract["run"]["lints"]["under"]
        self.assertTrue(under["lints-shard"]["exact"], under)
        self.assertTrue(all(name.startswith("lints ") for name in under["lints-shard"]["exact"]), under)


if __name__ == "__main__":
    unittest.main()
