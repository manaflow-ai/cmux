#!/usr/bin/env python3
"""The ci guard group remains reachable on opted-in feat pull requests and pushes.

ci.yml's "CI fast guards" job runs the group (scripts/ci/guards-local.sh, among them
tests/test_preflight_trust.py and every workflow lint) but skips pull requests into
feat-cmux-next, and ci-guards.yml's routed matrix leaves the group to it. So nothing ran it
for the branch: test_preflight_trust.py errored in all five tests there unseen (#23006).
"""
import os
import re
from pathlib import Path
import sys
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)
import workflow_jobs  # noqa: E402
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import docs_only_paths  # noqa: E402
from pr_test_lanes import Expression, truthy  # noqa: E402
sys.path.insert(0, str(Path(__file__).resolve().parent))
from real_git import real_git, run_bounded  # noqa: E402
WORKFLOWS = ROOT / ".github/workflows"


def triggers(workflow: dict) -> dict:
    found = workflow.get("on", workflow.get(True)) or {}
    return found if isinstance(found, dict) else {name: {} for name in ([found] if isinstance(found, str) else found)}


def covers_feat(trigger) -> bool:
    if trigger is None:
        return True
    branches = (trigger or {}).get("branches")
    # The docs-only block (scripts/ci/docs_only_paths.py) still covers every change the group can judge.
    paths = (trigger or {}).get("paths")
    unfiltered = not paths or [str(p) for p in paths] == list(docs_only_paths.DOCS_ONLY_PATHS)
    return unfiltered and (branches is None or "feat-cmux-next" in branches)


class GuardExpression(Expression):
    @staticmethod
    def call(name, args):
        if name.lower() == "contains" and len(args) == 2 and isinstance(args[0], list):
            return args[1] in args[0]
        return Expression.call(name, args)


def runs_ci_group(job: dict, event: str) -> bool:
    """The opted-in full-CI PR or a push can run the default ci guard group."""
    context = {
        "github.event_name": event,
        # The one-shot full-ci (#63464): the full tier runs on the `full-ci` label event, not every push after it.
        "github.event.action": "labeled" if event == "pull_request" else "",
        "github.event.label.name": "full-ci" if event == "pull_request" else "",
        "github.event.pull_request.base.ref": "feat-cmux-next",
        "github.event.pull_request.labels.*.name": ["full-ci"],
        "vars.CI_GUARD_GROUP_ON_FULL_CI": "1",
        "needs.coalesce.outputs.run": "true",
        "needs.full-carry.outputs.tier": "full",
        "needs.fast-check-route.outputs.ci_guard_group": "true",
        "needs.fast-check-route.result": "success",
    }
    condition = str(job.get("if", "true")).removeprefix("${{").removesuffix("}}").strip()
    if truthy(GuardExpression(condition, context).evaluate()) is not True:
        return False
    for step in job.get("steps") or []:
        command = str(step.get("run", ""))
        # No --group runs the fast set (the ci group) plus the groups --feat-routes picks.
        if (any("scripts/ci/guards-local.sh" in line and "--list" not in line for line in command.splitlines())
                and ("--group" not in command or "--group ci " in command)):
            return True
    return False


class FeatRunsTheCiGuardGroup(unittest.TestCase):
    def test_a_workflow_runs_the_ci_group_on_opted_in_feat_pull_requests_and_pushes(self):
        for event in ("pull_request", "push"):
            with self.subTest(event=event):
                found = []
                for path in sorted(WORKFLOWS.glob("*.yml")):
                    workflow = yaml.safe_load(path.read_text(encoding="utf-8"))
                    on = triggers(workflow)
                    if event not in on or not covers_feat(on[event]):
                        continue
                    found += [f"{path.name}:{name}" for name, job in (workflow.get("jobs") or {}).items()
                              if runs_ci_group(job, event)]
                self.assertTrue(found, f"no {event} workflow for feat-cmux-next runs scripts/ci/guards-local.sh")


class TheBaseIsCheckedOutOnPullRequests(unittest.TestCase):
    """On pull_request, github.event.before is null, and the expression language's loose `!=` turns null and the
    all-zeros sha into 0, so `github.event.before != '000…'` was false. The base checkout was skipped, and every base
    red counted as the change's (24 reds on every feat PR, run 39562873067). The zero test must be on the chosen sha."""

    def test_the_zero_sha_test_is_on_the_sha_it_checks_out(self):
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        steps = [s for job in workflow["jobs"].values() for s in job.get("steps") or []
                 if s.get("name") == "Checkout the base"]
        self.assertEqual(len(steps), 1)
        step = steps[0]
        chosen = step["with"]["ref"].removeprefix("${{").removesuffix("}}").strip()
        self.assertIn(f"({chosen}) != '{'0' * 40}'", step["if"])
        self.assertNotIn(f"github.event.before != '{'0' * 40}'", step["if"])


class OneBaseForTheDiffTheCheckoutAndTheGuards(unittest.TestCase):
    """GitHub's pull_request.base.sha lags the merge commit's first parent once the base moves: #23534's
    second run judged its head against a base 40 commits old, so the iOS conventions diff blamed the PR for
    a violation the base had taken since. The routing diff, the base checkout and CMUX_GUARDS_BASE_SHA use
    one sha: HEAD^1 for a pull request, the previous tip for a push."""

    def test_the_base_checkout_and_the_guards_use_the_diff_base(self):
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        steps = workflow["jobs"]["ci-guard-group"]["steps"]
        by_name = {step.get("name"): step for step in steps}
        changes = by_name["Changed files"]
        self.assertEqual(changes.get("id"), "changes")
        self.assertIn("git rev-parse HEAD^1", changes["run"])
        self.assertIn("base=", changes["run"])
        expression = "${{ steps.changes.outputs.base }}"
        self.assertEqual(by_name["Checkout the base"]["with"]["ref"], expression)
        runs = [step for step in steps if "guards-local.sh" in str(step.get("run", ""))]
        self.assertEqual(len(runs), 1)
        self.assertEqual(runs[0]["env"]["CMUX_GUARDS_BASE_SHA"], expression)


class TheBaseCheckoutLeavesTheHeadClean(unittest.TestCase):
    """The base is checked out at .guard-base inside the head's workspace, an untracked directory, so the
    ci group's "Run canonical CMUX CI guard profile" refused the head ("checkout has non-ignored source
    changes") on every run. The job excludes it before the guards run."""

    def test_the_base_checkout_is_excluded_from_the_head(self):
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        steps = workflow["jobs"]["ci-guard-group"]["steps"]
        run = next(str(step["run"]) for step in steps if "guards-local.sh" in str(step.get("run", "")))
        exclude = run.index("/.guard-base/")
        self.assertIn(".git/info/exclude", run[exclude:exclude + 80])
        self.assertLess(exclude, run.index("scripts/ci/guards-local.sh"))


class APushRunsEveryRoutedGroup(unittest.TestCase):
    """A product-only change (Packages/, webviews/, cmux-tui/ ...) routes no extra group on a pull request
    (detect_linux_guard_changes.FEAT_PRODUCT_AREAS), so a guard such a change breaks would stay unseen. A push
    to feat-cmux-next runs every routed group, judged against the previous tip, so the red shows on the push
    that caused it. The "Changed files" step writes no routing list for a push, and keeps the base."""

    def run_step(self, event: str, changed: str = "Packages/x.swift") -> tuple[bool, str]:
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        step = next(s for s in workflow["jobs"]["ci-guard-group"]["steps"] if s.get("name") == "Changed files")
        with tempfile.TemporaryDirectory(prefix="guard-push-") as temp:
            root = Path(temp)
            repo, runner_temp, bin_dir = root / "repo", root / "runner", root / "bin"
            for directory in (repo, runner_temp, bin_dir):
                directory.mkdir()
            env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}

            def git(*args: str) -> str:
                return run_bounded(["git", "-c", "user.name=t", "-c", "user.email=t@example.com",
                                    "-c", "commit.gpgsign=false", *args], cwd=repo, env=env, check=True,
                                   capture_output=True, text=True, timeout=60).stdout.strip()

            git("init", "--quiet")
            (repo / "a.txt").write_text("a\n", encoding="utf-8")
            # The step runs the checkout's router; it is in the base, so the push does not change it.
            (repo / "scripts/ci").mkdir(parents=True)
            for script in ("detect_linux_guard_changes.py", "workflow_guard_groups.py", "workload_entrypoints.py"):
                shutil.copy(ROOT / "scripts/ci" / script, repo / "scripts/ci" / script)
            git("add", "-A")
            git("commit", "--quiet", "-m", "base")
            before = git("rev-parse", "HEAD")
            (repo / changed).parent.mkdir(parents=True, exist_ok=True)
            (repo / changed).write_text("x\n", encoding="utf-8")
            git("add", "-A")
            git("commit", "--quiet", "-m", "head")
            # The push path fetches the previous tip; this repository already has it.
            # The git binary, never a wrapper on PATH that would exec this fake again (tests/real_git.py).
            (bin_dir / "git").write_text(
                f'#!/bin/sh\n[ "$1" = fetch ] && exit 0\nexec "{real_git()}" "$@"\n', encoding="utf-8")
            (bin_dir / "git").chmod(0o755)
            output = runner_temp / "github_output"
            run_bounded(["bash", "-eo", "pipefail", "-c", step["run"]], cwd=repo, check=True,
                        capture_output=True, text=True, timeout=120,
                           env={**env, "PATH": f"{bin_dir}:{env['PATH']}", "EVENT_NAME": event,
                                "BEFORE": before if event == "push" else "", "RUNNER_TEMP": str(runner_temp),
                                "GITHUB_OUTPUT": str(output)})
            listed = (runner_temp / "changed-files.txt").is_file()
            outputs = output.read_text(encoding="utf-8") if output.is_file() else ""
            self.assertIn(f"base={before}", outputs)
            return listed, outputs

    def test_a_push_writes_no_routing_list_but_keeps_its_base(self):
        listed, _ = self.run_step("push")
        self.assertFalse(listed, "a push must run every routed group (no changed-files list)")

    def test_a_pull_request_is_routed_by_its_changed_files(self):
        listed, outputs = self.run_step("pull_request")
        self.assertTrue(listed)
        self.assertNotIn("tip=", outputs)

    def test_a_product_push_is_judged_against_the_previous_tip(self):
        _, outputs = self.run_step("push")
        self.assertIn("tip=false", outputs)


class APushThatTouchesTheGuardsIsJudgedAtItsTip(unittest.TestCase):
    """Judged only against the previous tip, a guard red that persists stays green on every later push: the
    workflow guard profile sat red on 18 steps of feat-cmux-next, unseen, until #31366. A push that touches what the
    guards read (.github/, tests/, scripts/ci/) is judged at its tip, with no base comparison, so the red shows."""

    def test_the_router_picks_the_tip_for_guard_inputs_only(self):
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import detect_linux_guard_changes as router  # noqa: PLC0415
        for paths, tip in (
            ([".github/workflows/cmux-next-guards.yml"], True),
            (["tests/test_x.py"], True),
            (["scripts/ci/run_ci_guards.py"], True),
            ([".github/runners.json"], True),
            (["Packages/x.swift", "tests/test_x.py"], True),
            ([], True),
            (["Packages/x.swift"], False),
            (["webviews/src/a.ts", "scripts/build.sh", "docs/x.md"], False),
        ):
            with self.subTest(paths=paths):
                self.assertIs(router.feat_push_judges_tip(paths), tip)

    def test_the_changed_files_step_says_tip_for_a_guard_push(self):
        for changed in (".github/workflows/x.yml", "tests/test_x.py", "scripts/ci/x.py"):
            with self.subTest(changed=changed):
                listed, outputs = APushRunsEveryRoutedGroup.run_step(
                    APushRunsEveryRoutedGroup("test_a_push_writes_no_routing_list_but_keeps_its_base"), "push", changed)
                self.assertFalse(listed)
                self.assertIn("tip=true", outputs)

    def test_a_tip_push_skips_the_base_and_fails_on_every_red(self):
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        steps = {step.get("name"): step for step in workflow["jobs"]["ci-guard-group"]["steps"]}
        self.assertIn("steps.changes.outputs.tip != 'true'", steps["Checkout the base"]["if"])
        run = steps["Run this shard of the ci guard group and the routed groups"]
        self.assertEqual(run["env"]["GUARDS_AT_TIP"], "${{ steps.changes.outputs.tip }}")
        # Each shard hands the tip flag on; the job named "cmux-next CI guard group" judges every red at the tip.
        self.assertIn('printf \'%s\\n\' "${GUARDS_AT_TIP:-}" > "$out/tip"', run["run"])
        verdict = (ROOT / "scripts/ci/guard-shards-verdict.sh").read_text(encoding="utf-8")
        self.assertIn('python3 "$scripts/guards_new_reds.py" --tip "$out/guards-head.json"', verdict)


class TheRoutedGroupsHaveTheirTools(unittest.TestCase):
    """run_ci_guards.py skips `uses:` steps, so the job itself provides what ci-guards.yml's setup steps do:
    bun for preflight-agent-chat, and python3.9 (beside the default python3) for release-tooling's nightly
    prune compatibility step, which runs `PYTHON_BIN=python3.9` (red on #23534's first run)."""

    def test_the_guard_group_job_sets_up_bun_and_python_3_9(self):
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        steps = workflow["jobs"]["ci-guard-group"]["steps"]
        uses = {str(step.get("uses", "")).split("@")[0]: step for step in steps if step.get("uses")}
        self.assertIn("oven-sh/setup-bun", uses)
        python = uses.get("actions/setup-python")
        self.assertIsNotNone(python, "no setup-python step")
        self.assertEqual(str(python["with"]["python-version"]), "3.9")
        # The default python3 stays the runner's: the guard venv and the other groups need it.
        self.assertIs(python["with"].get("update-environment"), False)
        runs = "\n".join(str(step.get("run", "")) for step in steps)
        self.assertIn("python3.9", runs)
        self.assertIn("GITHUB_PATH", runs)


class TheGuardGroupRunsOnItsMeasuredSize(unittest.TestCase):
    """The job runs every routed guard group twice (the head, then the base) with a worker per core, and runs on
    every feat-cmux-next pull request and push. On 4 vCPU with 8 workers it took 175-359 s (runs 39873974117,
    39873712114), and on 32 vCPU 3.3 min mean, 4.9 p90 (2026-10-30/31), so the 32 vCPU size bought nothing. Leo,
    2026-11-01: "we should have resized a long-ass time ago." It takes the size .github/runners.json linux_sizes
    measured for it, with
    the Blacksmith outage guard the compile jobs use (tests/test_ci_linux_compile_runners.py), and as many workers
    as the slot has cores, not the host: no more than a worker per CPU of its cgroup cpu.max quota and per GiB of its
    memory. A slot that sees 96 threads under an 8 GiB memory.max ran 96 workers and cut its head pass at 900 s with
    448 of 730 steps unrun (job 143801484064).
    Its passes end 3 minutes before the job's timeout-minutes; the deadline stayed at minute 22 when the timeout went
    from 25 to 35, so the head was cut with 13 minutes of the job unused."""

    def job(self) -> dict:
        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        return workflow["jobs"]["ci-guard-group"]

    def test_the_job_runs_on_the_persistent_linux_pool(self):
        # Linux only, never a mini (24 of its steps went red there: no python3.9 or node, temp-cwd scripts). Linux CI
        # is one persistent pool (hq decisions/junctions.md 2026-11-20): cmux-linux past the fork branches.
        # The window gate (base-coalesce.yml) and the 2-vCPU path route (fast_check_route.py): a pull request that
        # touches nothing a guard group reads skips it; an empty route (a push, a router failure) runs it.
        self.assertEqual(self.job()["needs"], ["coalesce", "fast-check-route", "full-carry"])
        condition = self.job()["if"]
        for required in (
            "!cancelled()",
            "needs.coalesce.outputs.run != 'false'",
            "needs.full-carry.outputs.tier != 'none'",
            "needs.fast-check-route.outputs.ci_guard_group != 'false'",
            "github.event_name != 'pull_request' || needs.fast-check-route.result == 'success' || needs.fast-check-route.result == 'skipped'",
            "vars.CI_GUARD_GROUP_ON_FULL_CI == '1'",
        ):
            self.assertIn(required, condition)
        self.assertEqual(
            workflow_jobs.single_runs_on(self.job()),
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == 'pull_request'"
            " && github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'"
            " || 'cmux-linux' }}",
        )

    def test_each_guard_pass_sizes_its_workers_by_memory_and_cores(self):
        run = "\n".join(str(step.get("run", "")) for step in self.job()["steps"])
        calls = [line for line in run.splitlines() if "scripts/ci/guards-local.sh" in line and "--list" not in line]
        # The head (one call for a pull request and a push), then the base.
        self.assertEqual(len(calls), 2, calls)
        for call in calls:
            with self.subTest(call=call):
                self.assertIn('--jobs "$workers"', call)
                self.assertNotIn("--jobs 8", call)
        # getconf, not nproc: a mini (macOS) has no GNU coreutils. The count is the slot's: cores, CPU quota (never
        # under 4: a cpu.max can read 1 CPU for a tick), memory.
        self.assertIn('workers=$(env -u CARGO_BUILD_JOBS bash scripts/ci/cargo-mem-jobs.sh --gib-per-job 1 --cpu-quota '
                      '--quota-floor 4 --max "$(getconf _NPROCESSORS_ONLN)")', run)
        # A failed sizing (no count) runs 8, never the host's threads: the empty-output guard and the fallback together.
        self.assertIn('$(getconf _NPROCESSORS_ONLN)") \\\n  && [ -n "$workers" ] || workers=8\n', run)
        # The passes' deadline is the job's own timeout less 3 minutes, so the two cannot drift apart again.
        deadline = re.search(r"GUARD_JOB_STARTED:-\$step_started\} \+ \((\d+) - 3\) \* 60", run)
        self.assertIsNotNone(deadline, "no job deadline counted from the job's timeout-minutes")
        self.assertEqual(int(deadline.group(1)), int(self.job()["timeout-minutes"]))

    def test_the_group_runs_as_shards_and_one_job_judges_them(self):
        # As one job the head pass did not fit: a 4-CPU elastic slot finished 637 of 737 steps in its 32 minutes (run
        # 47021138989). The steps are split by a hash of their name into a matrix of shards, each its own job and bound,
        # and the job the merge gate reads by name (base_red_excuse.py GUARD_GROUP_JOB, GUARD_GROUP_STEP) joins them.
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import base_red_excuse  # noqa: PLC0415

        workflow = yaml.safe_load((WORKFLOWS / "cmux-next-guards.yml").read_text(encoding="utf-8"))
        shards = self.job()
        count = len(shards["strategy"]["matrix"]["shard"])
        self.assertEqual(shards["strategy"]["matrix"]["shard"], list(range(1, count + 1)))
        self.assertIs(shards["strategy"]["fail-fast"], False)
        self.assertEqual(shards["name"], f"cmux-next CI guard shard ${{{{ matrix.shard }}}}/{count}")
        # A shard is bounded on its own: no longer than the one job's 35 minutes, never a longer timeout.
        self.assertLessEqual(int(shards["timeout-minutes"]), 30)
        step = next(s for s in shards["steps"] if s.get("name") == "Run this shard of the ci guard group and the routed groups")
        self.assertEqual(step["env"]["GUARD_SHARD"], f"${{{{ matrix.shard }}}}/{count}")
        self.assertIn('--shard "$GUARD_SHARD"', step["run"])
        upload = next(s for s in shards["steps"] if s.get("name") == "Upload this shard's results")
        self.assertEqual(upload["with"]["name"], "guard-shard-${{ matrix.shard }}")

        verdict = workflow["jobs"]["ci-guard-verdict"]
        self.assertEqual(verdict["name"], base_red_excuse.GUARD_GROUP_JOB)
        self.assertEqual(verdict["needs"], "ci-guard-group")
        self.assertIn("!cancelled() && needs.ci-guard-group.result != 'skipped'", verdict["if"])
        by_name = {s.get("name"): s for s in verdict["steps"]}
        judge = by_name[base_red_excuse.GUARD_GROUP_STEP]
        self.assertEqual(str(judge["env"]["GUARD_SHARDS"]), str(count))
        self.assertIn("guard-shards-verdict.sh", judge["run"])
        self.assertEqual(by_name["Download the shards' results"]["with"]["pattern"], "guard-shard-*")
        # The push's verdicts, which pull requests reuse as their base (guard_base_verdicts.py), are the joined head.
        upload = by_name["Upload the guard verdicts for pull requests on this base"]
        self.assertEqual(upload["with"]["name"], "guard-verdicts-${{ github.sha }}")
        self.assertIn("${{ runner.temp }}/guards-head.json", upload["with"]["path"])
        self.assertNotIn("Upload the guard verdicts for pull requests on this base", [s.get("name") for s in shards["steps"]])

    def test_the_verdict_over_the_shards_reads_as_the_one_job_did(self):
        # guard-shards-verdict.sh joins the shards' results and judges them; the merge gate reads its output with
        # base_red_excuse.guard_red_steps (the closing line, then the verdict lines), as it read the one job's.
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import base_red_excuse  # noqa: PLC0415
        import json  # noqa: PLC0415

        def run(shards: dict, tip: str = "") -> tuple[int, str]:
            with tempfile.TemporaryDirectory(prefix="guard-shards-") as temp:
                root = Path(temp)
                for number, files in shards.items():
                    folder = root / "in" / f"guard-shard-{number}"
                    folder.mkdir(parents=True)
                    (folder / "tip").write_text(tip + "\n", encoding="utf-8")
                    for name, body in files.items():
                        (folder / name).write_text(json.dumps(body), encoding="utf-8")
                done = run_bounded(["bash", str(ROOT / "scripts/ci/guard-shards-verdict.sh"), "2", str(root / "in"),
                                    str(root / "out"), str(ROOT / "scripts/ci")],
                                   capture_output=True, text=True, timeout=120)
                return done.returncode, done.stdout

        head_1 = {"_cmux_complete": True, "a": True, "b": False}
        head_2 = {"_cmux_complete": True, "c": False, "d": True}
        base_1 = {"_cmux_complete": True, "b": False}
        base_2 = {"_cmux_complete": True, "c": True}
        # A step red on both sides is the base's only when its head failure names nothing the base's does not.
        failure = {"b": ["FAIL: test_b (tests/test_b.py) expected 1"]}
        code, out = run({1: {"guards-head.json": head_1, "guards-head.json.failures.json": failure,
                             "guards-base.json": base_1, "guards-base.json.failures.json": failure},
                         2: {"guards-head.json": head_2, "guards-head.json.failures.json": {"c": ["FAIL: c"]},
                             "guards-base.json": base_2}})
        self.assertEqual(code, 1, out)
        self.assertIn("cmux guards: 2 steps passed, 2 failed, in 2 shards", out)
        self.assertEqual(base_red_excuse.guard_red_steps(out),
                         {"new": {"c"}, "base": {"b"}, "flaky": set(), "unknown": set(), "tip": set()})
        # Judged at the tip: every red fails, with no base.
        code, out = run({1: {"guards-head.json": head_1}, 2: {"guards-head.json": head_2}}, tip="true")
        self.assertEqual(code, 1, out)
        self.assertEqual(base_red_excuse.guard_red_steps(out)["tip"], {"b", "c"})
        code, out = run({1: {"guards-head.json": {"_cmux_complete": True, "a": True}},
                         2: {"guards-head.json": {"_cmux_complete": True, "d": True}}}, tip="true")
        self.assertEqual(code, 0, out)
        # A shard cut short, or one that left nothing: red, and no closing line, so it is never read as a verdict.
        for shards in ({1: {"guards-head.json": head_1}, 2: {"guards-head.json": dict(head_2, _cmux_complete=False)}},
                       {1: {"guards-head.json": {"_cmux_complete": True, "a": True}}, 2: {}}):
            with self.subTest(shards=shards):
                code, out = run(shards, tip="true")
                self.assertEqual(code, 1, out)
                self.assertNotIn("steps passed", out)
                self.assertIsNone(base_red_excuse.guard_red_steps(out))


if __name__ == "__main__":
    unittest.main()
