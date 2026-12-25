#!/usr/bin/env python3
"""feat-cmux-next pull requests and pushes run the release-notary guard group.

Pushes run it in the release-notary job (in parallel, judged at the tip) and in the CI guard group (so the
merge gate has a base verdict for each of its steps); pull requests run it in the CI guard group, compared
with their base.

ci.yml skips its guards for feat-cmux-next and has no push trigger, so the
nightly, notarization and nightly-next publication tests ran nowhere on the
branch nightly-next ships from (tests/test_nightly_cmux_tui_resolve.py stayed
red there unseen).
"""

import contextlib
import io
import json
import multiprocessing
import os
import pathlib
import sys
import threading
import time
from pathlib import Path
import unittest

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]


def callers():
    for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
        workflow = _safe_load_yaml(path.read_text())
        triggers = workflow.get(True) or workflow.get("on") or {}
        for job in (workflow.get("jobs") or {}).values():
            if job.get("uses") == "./.github/workflows/ci-guards.yml":
                yield path.name, triggers, job


class CmuxNextGuardsRouteTests(unittest.TestCase):
    def test_control_plane_guards_use_the_small_linux_pool(self):
        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        jobs = workflow["jobs"]
        for name in ("fast-check-route", "security-holes", "workflow-start-lint"):
            with self.subTest(job=name):
                runs_on = jobs[name]["runs-on"]
                # The classifier and security-holes stay on cmux-linux; workflow-start-lint uses the owned ctl-linux
                # slots (#78308).
                expected = "cmux-ctl-linux-x64" if name == "workflow-start-lint" else "cmux-linux"
                expected_suffix = f"|| '{expected}' " + "}}"
                self.assertTrue(runs_on.endswith(expected_suffix), runs_on)
                self.assertIn("github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04'", runs_on)
                self.assertIn("github.event.pull_request.head.repo.full_name != github.repository && 'ubuntu-24.04'", runs_on)

        # static-checks executes the larger, multi-step nightly capability and generated-string checks.
        self.assertTrue(jobs["static-checks"]["runs-on"].endswith("|| 'cmux-linux' }}"))

    def test_feat_cmux_next_runs_release_notary_on_pushes(self):
        # A push runs every release-notary step in parallel, judged at the tip. The ci-guards.yml matrix leg ran them
        # one after another (915 s on 4 vCPU) and ended cancelled at its 15 minutes, with no verdict, on every push.
        import contextlib  # noqa: PLC0415
        import io  # noqa: PLC0415
        import shlex  # noqa: PLC0415
        import sys  # noqa: PLC0415

        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import run_ci_guards  # noqa: PLC0415

        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        triggers = workflow.get(True) or workflow.get("on") or {}
        push = triggers.get("push") or {}
        self.assertIn("feat-cmux-next", push.get("branches") or [])
        self.assertFalse(push.get("paths"))
        job = workflow["jobs"]["release-notary"]
        # base-coalesce.yml: a push runs it once per 30-minute window on the tip (needs.coalesce.outputs.run).
        # The land tier (tests/test_head_tier.py) wraps it: the condition, then the land condition and label guard.
        self.assertTrue(job["if"].startswith(
            "${{ (!cancelled() && needs.coalesce.outputs.run != 'false' && (github.event_name != 'pull_request')) && "),
            job["if"])
        self.assertEqual(job["timeout-minutes"], 15)
        script = next(step["run"] for step in job["steps"] if step.get("name") == "Run the release-notary guards")
        call = next(line for line in script.splitlines() if "scripts/ci/guards-local.sh" in line)
        args = shlex.split(call.split(" || ", 1)[0].replace('"$workers"', "4"))
        args = args[args.index("scripts/ci/guards-local.sh") + 1:]
        # The run stops itself inside the job's 15 minutes. Not GNU `timeout`: a placed mini has none (exit 127,
        # run 44175871401).
        self.assertLess(float(args[args.index("--deadline") + 1]), 15 * 60 - 60)
        self.assertNotRegex(script, r"(?m)^\s*timeout\b")
        # A worker per core of the slot, not of the host: its cores, its cpu.max quota and 256 MiB of its memory each cap
        # the count, the quota never under 8 (96 workers on an elastic slot under 8 or 2 GiB ran into the deadline,
        # jobs 143801484124 and 143704540939; a cpu.max can read 1 CPU for a tick); a failed sizing gives 8, never the
        # host's threads. The whole group and nothing else, every step past a red one.
        self.assertIn('--jobs "$workers"', call)
        self.assertIn('workers=$(env -u CARGO_BUILD_JOBS bash scripts/ci/cargo-mem-jobs.sh --mib-per-job 256 --cpu-quota '
                      '--quota-floor 8 --max "$(getconf _NPROCESSORS_ONLN)") \\\n  && [ -n "$workers" ] || workers=8\n', script)
        self.assertEqual(args[args.index("--group") + 1], "release-notary")
        self.assertEqual(args.count("--group"), 1)
        for flag in ("--step", "--skip-group", "--feat-routes", "--root"):
            self.assertNotIn(flag, args)
        self.assertIn("--keep-going", args)
        self.assertIn('python3 scripts/ci/guards_new_reds.py --tip "$RUNNER_TEMP/release-notary.json"', script)
        # The command runs every step of the group (no step dropped), as one parallel unit.
        workflow_steps = _safe_load_yaml((ROOT / ".github/workflows/ci-guards.yml").read_text())
        group_steps = [step["name"] for step in workflow_steps["jobs"]["workflow-guard-tests"]["steps"]
                       if "'release-notary'" in str(step.get("if", ""))
                       and step["name"] not in run_ci_guards.DEPENDENCY_STEPS and "uses" not in step]
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(run_ci_guards.main(["--list"] + [a for a in args if a not in ("--keep-going",)
                                                              and not a.startswith("--results")
                                                              and "release-notary.json" not in a]), 0)
        listed = out.getvalue().splitlines()
        # "in order" names the group's ordered head (its ghostty-next init); the rest still share the pool
        # (ordered_split; test_ci_run_guards.CheckoutSetupRunsFirst runs it through main()).
        self.assertTrue(listed[0].startswith(f"workflow-guard-tests / release-notary: {len(group_steps)} steps, "), listed[0])
        self.assertEqual([line[4:] for line in listed[1:]], group_steps)

    def test_a_pull_request_runs_release_notary_against_its_base(self):
        # Run on its own, every pull request was red while the branch was (833 of 1656 runs in the 24 h to
        # 2026-11-05 08:24Z). A pull request runs the group in the CI guard group's head-and-base comparison
        # (guards_new_reds.py), which fails on a step red on the change and not on its base; a push runs
        # the release-notary job, judged at its tip, so a base red fails the push that caused it.
        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        triggers = workflow.get(True) or workflow.get("on") or {}
        # Since #75106 a pull request into feat-cmux-next runs this as pr-router.yml's callee, not by a trigger of its
        # own: the router starts on every feat-cmux-next pull request and calls it.
        self.assertNotIn("pull_request", triggers)
        self.assertIn("workflow_call", triggers)
        router = _safe_load_yaml((ROOT / ".github/workflows/pr-router.yml").read_text())
        router_pull = (router.get(True) or router.get("on") or {})["pull_request"]
        self.assertIn("feat-cmux-next", router_pull.get("branches") or [])
        self.assertNotIn("paths", router_pull)
        self.assertEqual(router["jobs"]["cmux-next-guards"]["uses"], "./.github/workflows/cmux-next-guards.yml")
        # No filter but the docs-only skip (pr_router.json skip_docs_only, scripts/ci/docs_only_paths.py): the CI guard
        # group runs on every pull request that changes more than prose and routes release-notary inside it, so a
        # change that skips the group still reports a pass. The group is not a required check, so a docs-only pull
        # request that starts none of it leaves nothing pending (tests/test_ci_docs_only_prs.py).
        callee = json.loads((ROOT / "scripts/ci/pr_router.json").read_text())["callees"]["cmux-next-guards.yml"]
        self.assertIs(callee.get("skip_docs_only"), True, "the guards' only path filter is the docs-only skip")
        self.assertNotIn("paths", callee)
        jobs = workflow["jobs"]
        # nightly-guards runs on every event (the submodule forward-only guard, Guard status), never with the
        # release-notary matrix leg: a push runs the group in parallel in the release-notary job.
        self.assertTrue(jobs["nightly-guards"]["if"].startswith(  # then the land tier (tests/test_head_tier.py)
            "${{ ((github.event.action != 'ready_for_review') && (!cancelled() && needs.coalesce.outputs.run != 'false')) && "),
            jobs["nightly-guards"]["if"])
        self.assertEqual(jobs["nightly-guards"]["with"]["linux_guard_tests"], "${{ 'false' }}")
        group = jobs["ci-guard-group"]
        # Inside the land tier's and the label filter's wrapping (tests/test_head_tier.py), so a contained clause, not a prefix.
        self.assertIn(  # then the land tier (tests/test_head_tier.py)
                        "((github.event.action != 'ready_for_review') && (!cancelled() && needs.coalesce.outputs.run != 'false' && "
                        "needs.full-carry.outputs.tier != 'none' && "
                        "needs.fast-check-route.outputs.ci_guard_group != 'false' && "
                        "(github.event_name != 'pull_request' || !(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/')) || (contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))))) && ",
                        group["if"])
        # The route feeds only the group and own-change-checks, both skipped on a pull request into feat-cmux-next
        # without full-ci, so the route skips there too (1,115 runner starts in 5.1 h of 11-25 no job read).
        self.assertIn("(github.event_name == 'pull_request' && (github.event_name != 'pull_request' || "
                      "!(startsWith(github.event.pull_request.base.ref, 'feat-cmux-next') || startsWith(github.event.pull_request.base.ref, 'lane/')) || "
                      "(contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))))",
                      jobs["fast-check-route"]["if"])
        steps = {step.get("name"): step for step in group["steps"]}
        script = steps["Run the ci guard group and the routed groups"]["run"]
        calls = [line for line in script.splitlines() if "scripts/ci/guards-local.sh" in line and "--list" not in line]
        self.assertEqual(len(calls), 2, calls)
        # A pull request routes release-notary by its paths (detect_linux_guard_changes.RELEASE_NOTARY_INPUTS):
        # no --group, so the ci group plus every group classify_feat picks, release-notary among them.
        self.assertIn("--feat-routes", calls[0])
        self.assertNotIn("--group", calls[0])
        self.assertIn("--root .guard-base", calls[1])
        self.assertIn('python3 scripts/ci/guards_new_reds.py "$RUNNER_TEMP/guards-head.json" "$RUNNER_TEMP/guards-base.json"',
                      script)

    def test_marking_a_draft_ready_does_not_cancel_its_run(self):
        # The jobs that judge a head skip ready_for_review (the land tier): the draft's run already judges that same
        # head. In the PR's shared group (cancel-in-progress) the ready_for_review run cancelled the draft's run and
        # then skipped, so the head had no guard verdict: 4 of the 10 heads marked ready while their run was going,
        # 03:34Z-04:40Z 2026-11-27 (cmux#60334's b44fdf65, run 45929725137). So that event gets a group of its own.
        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        # A pr-router.yml callee since #75106: the router's event types for it (pr_router.json) still include it.
        callee = json.loads((ROOT / "scripts/ci/pr_router.json").read_text())["callees"]["cmux-next-guards.yml"]
        self.assertIn("ready_for_review", callee["types"])
        skips = [name for name, job in workflow["jobs"].items()
                 if "github.event.action != 'ready_for_review'" in str(job.get("if") or "")]
        self.assertTrue(skips)
        group = workflow["concurrency"]["group"]
        self.assertIn("${{ github.event_name == 'pull_request' && github.event.action == 'ready_for_review' && "
                      "format('-ready-{0}', github.run_id) || '' }}", group)
        self.assertEqual(workflow["concurrency"]["cancel-in-progress"], "${{ github.event_name == 'pull_request' }}")

    def test_a_push_runs_every_guard_group_a_pull_request_can_run(self):
        # The merge gate excuses a pull request's guard group red only by the base's newest push run of the same job
        # (base_red_excuse.py GUARD_GROUP_JOB). A push that left release-notary out gave its steps no base verdict,
        # so their reds on a pull request were never excused (cmux#45374 against base run 44110521024).
        import sys  # noqa: PLC0415

        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import detect_linux_guard_changes  # noqa: PLC0415

        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        group = workflow["jobs"]["ci-guard-group"]
        steps = {step.get("name"): step for step in group["steps"]}
        changes = steps["Changed files"]["run"]
        # A push drops its changed-files list, so --feat-routes reads none and routes every group.
        self.assertIn('if [[ "$EVENT_NAME" != pull_request ]]; then', changes)
        self.assertIn('rm -f "$RUNNER_TEMP/changed-files.txt"', changes.split('!= pull_request ]]; then', 1)[1])
        every = set(detect_linux_guard_changes.classify_feat([]))
        self.assertIn("release-notary", every)
        for path in ("scripts/ci/run_ci_guards.py", ".github/workflows/nightly.yml", "Packages/macOS/x.swift",
                     "tests/test_x.py", "webviews/src/x.ts"):
            with self.subTest(path=path):
                self.assertLessEqual(set(detect_linux_guard_changes.classify_feat([path])), every)
        # The same head call for a pull request and a push, and no group left out of either pass.
        script = steps["Run the ci guard group and the routed groups"]["run"]
        self.assertNotIn("--skip-group", script)
        self.assertNotIn("EVENT_NAME", script)

    def test_release_notary_has_ghostty_next_for_the_toolchain_notices(self):
        # toolchain_notices.py fails on a missing ghostty-next/build.zig.zon by
        # design; the guard checkout has no submodules.
        workflow = _safe_load_yaml((ROOT / ".github/workflows/ci-guards.yml").read_text())
        steps = workflow["jobs"]["workflow-guard-tests"]["steps"]
        init = [s for s in steps if s.get("name") == "Initialize ghostty-next for the toolchain notices"]
        self.assertEqual(len(init), 1, "release-notary must initialize ghostty-next before the license compliance test")
        self.assertIn("matrix.group == 'release-notary'", init[0].get("if", ""))
        self.assertIn("bash scripts/ci/init-submodule.sh ghostty-next", init[0].get("run", ""))
        names = [s.get("name") for s in steps]
        self.assertLess(names.index(init[0]["name"]), names.index("Validate app bundle license compliance"))


    def test_ios_placeholder_bounds_runs_only_where_the_diff_reaches_its_inputs(self):
        # ci-runner-min-per-day-50k (Leo, 2026-11-27: "whatever we need to cut, we cut."): the job ran on every pull
        # request event, about 6,000 runs a day. workflow-start-lint's route step, on the depth-2 checkout it already
        # takes, says whether the diff reaches the check's inputs; a miss skips the job (a skipped check run passes
        # land-judge and GitHub's required checks). A push and vars.IOS_PLACEHOLDER_BOUNDS_EVERY_HEAD == '1' run it.
        import os  # noqa: PLC0415
        import subprocess  # noqa: PLC0415
        import tempfile  # noqa: PLC0415

        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        jobs = workflow["jobs"]
        bounds = jobs["ios-placeholder-bounds"]
        self.assertIn("workflow-start-lint", bounds["needs"])
        self.assertIn("(needs.workflow-start-lint.outputs.ios_placeholder != 'false' || "
                      "vars.IOS_PLACEHOLDER_BOUNDS_EVERY_HEAD == '1')", bounds["if"])
        self.assertIn("!cancelled()", bounds["if"])
        lint = jobs["workflow-start-lint"]
        self.assertEqual(lint["outputs"]["ios_placeholder"], "${{ steps.touched.outputs.ios_placeholder }}")
        # A label other than full-ci or ready-to-land changes no file: the lint skips that event.
        self.assertIn("github.event.action == 'labeled' && !contains(fromJSON('[\"full-ci\",\"ready-to-land\"]'), "
                      "github.event.label.name)", lint["if"])
        step = next(s for s in lint["steps"] if s.get("id") == "touched")
        cases = [
            ("pull_request", "cmux-next-ios/App/View.swift", "true"),
            ("pull_request", "cmux-next-ios/design/placeholders.json", "true"),
            ("pull_request", "scripts/ci/ios_placeholder_bounds.py", "true"),
            ("pull_request", "tests/test_ios_placeholder_bounds.py", "true"),
            ("pull_request", ".github/workflows/cmux-next-guards.yml", "true"),
            ("pull_request", "cmux-tui/crates/acpmux/src/lib.rs", "false"),
            ("pull_request", ".github/workflows/ci.yml", "false"),
            ("pull_request", "docs/cmux-next-ios.md", "false"),
            ("push", "cmux-tui/crates/acpmux/src/lib.rs", "true"),
        ]
        for event, changed, want in cases:
            with self.subTest(event=event, changed=changed), tempfile.TemporaryDirectory() as tmp:
                git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
                subprocess.run(["git", "init", "-q", tmp], check=True)
                Path(tmp, "base.txt").write_text("base\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "base"], check=True)
                Path(tmp, changed).parent.mkdir(parents=True, exist_ok=True)
                Path(tmp, changed).write_text("change\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "change"], check=True)
                out = Path(tmp, "github_output")
                env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out),
                                                   "EVENT_NAME": event})
                subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]], cwd=tmp, env=env, check=True,
                               capture_output=True)
                lines = out.read_text().splitlines()
                self.assertIn(f"ios_placeholder={want}", lines)


    def test_egress_new_sites_runs_on_every_pull_request_head_that_reaches_the_scan(self):
        # #54956 merged two ungated outbound sites into feat-cmux-next with no cmux-next/fast-gates status: fast-gates
        # skips a feat pull request under the land tier and runs only when a merger dispatches it, so a hand merge
        # never ran the check. This step runs it on every pull request head whose diff reaches the scanned roots.
        import os  # noqa: PLC0415
        import subprocess  # noqa: PLC0415
        import tempfile  # noqa: PLC0415

        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        jobs = workflow["jobs"]
        # A step of workflow-start-lint, not a job of its own (2026-11-30): the job billed a whole minute for a
        # runner start, a checkout and under a second of git (3,183 jobs a day). The lint job's checkout is depth 2,
        # with no blob filter, and lists the check's files.
        self.assertNotIn("egress-new-sites", jobs)
        lint_job = jobs["workflow-start-lint"]
        self.assertNotIn("CI_LAND_TIER", lint_job["if"])
        egress = next(s for s in lint_job["steps"] if s.get("id") == "egress-new-sites")
        self.assertIn("steps.touched.outputs.egress_sites != 'false'", egress["if"])
        self.assertIn("github.event_name == 'pull_request'", egress["if"])
        self.assertEqual(egress["run"], "python3 -I scripts/ci/egress_new_sites.py --base HEAD^1 --head HEAD --repo .")
        checkout = next(s for s in lint_job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["fetch-depth"], 2)
        self.assertNotIn("filter", checkout["with"])
        for f in ("/scripts/ci/egress_new_sites.py", "/scripts/privacy_hosts_from_gate.py", "/tests/guard_delta.py",
                  "/tests/test_egress_gate.py", "/tests/test_outbound_hosts.py", "/tests/test_classic_cloud_routes.py"):
            self.assertIn(f, checkout["with"]["sparse-checkout"].splitlines())
        lint = jobs["workflow-start-lint"]
        self.assertEqual(lint["outputs"]["egress_sites"], "${{ steps.touched.outputs.egress_sites }}")
        step = next(s for s in lint["steps"] if s.get("id") == "touched")
        cases = [
            ("pull_request", "cmux-tui/crates/acpmux/src/byo_endpoint.rs", "true"),
            ("pull_request", "cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileShell/ChatShareOpener.swift", "true"),
            ("pull_request", "Packages/Shared/CmuxEgress/Sources/CmuxEgress/EgressHosts.swift", "true"),
            ("pull_request", "webviews/src/pages/x.ts", "true"),
            ("pull_request", "scripts/ci/egress_new_sites.py", "true"),
            ("pull_request", "tests/test_egress_gate.py", "true"),
            ("pull_request", ".github/workflows/cmux-next-guards.yml", "true"),
            ("pull_request", "docs/privacy.md", "false"),
            ("pull_request", ".github/workflows/ci.yml", "false"),
            ("push", "docs/privacy.md", "true"),
        ]
        for event, changed, want in cases:
            with self.subTest(event=event, changed=changed), tempfile.TemporaryDirectory() as tmp:
                git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
                subprocess.run(["git", "init", "-q", tmp], check=True)
                Path(tmp, "base.txt").write_text("base\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "base"], check=True)
                Path(tmp, changed).parent.mkdir(parents=True, exist_ok=True)
                Path(tmp, changed).write_text("change\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "change"], check=True)
                out = Path(tmp, "github_output")
                env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out),
                                                   "EVENT_NAME": event})
                subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]], cwd=tmp, env=env, check=True,
                               capture_output=True)
                self.assertIn(f"egress_sites={want}", out.read_text().splitlines())


    def test_app_store_shelf_pr_runs_only_where_the_diff_reaches_its_inputs(self):
        # ci-min-per-pr-140 (Leo, 2026-11-21: "whatever we need to cut, we cut."): the shelf job took a runner and a
        # checkout on every pull request head (102 heads in 34 min on 11-27, ~1.9 min each) to find, in its own first
        # step, that no shelf input changed. workflow-start-lint already holds a depth-2 checkout: it says so first.
        import os  # noqa: PLC0415
        import subprocess  # noqa: PLC0415
        import tempfile  # noqa: PLC0415

        jobs = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())["jobs"]
        shelf = jobs["app-store-shelf-pr"]
        self.assertIn("workflow-start-lint", shelf["needs"])
        self.assertIn("(needs.workflow-start-lint.outputs.app_store_shelf != 'false' || "
                      "vars.APP_STORE_SHELF_EVERY_HEAD == '1')", shelf["if"])
        self.assertIn("!cancelled()", shelf["if"])
        # No land-tier skip: the shelf stays on every head that reaches its inputs (tests/test_head_tier.py).
        self.assertNotIn("CI_LAND_TIER", shelf["if"])
        lint = jobs["workflow-start-lint"]
        self.assertEqual(lint["outputs"]["app_store_shelf"], "${{ steps.touched.outputs.app_store_shelf }}")
        step = next(s for s in lint["steps"] if s.get("id") == "touched")
        # The route's pattern is the job's own: a drift would skip a head the job would have judged.
        job_pattern = next(s for s in shelf["steps"] if s.get("id") == "inputs")["run"]
        import re  # noqa: PLC0415
        want_pattern = re.search(r"pattern='([^']*)'", job_pattern).group(1)
        self.assertIn("shelf='" + want_pattern + "'", step["run"])
        cases = [
            ("pull_request", "first-party-apps/cloud/app.toml", "true"),
            ("pull_request", "samples/apps/demo/manifest.json", "true"),
            ("pull_request", "scripts/ci/app-store-shelf-check.sh", "true"),
            ("pull_request", ".github/workflows/app-store-shelf.yml", "true"),
            ("pull_request", "cmux-tui/crates/cmux-app-host/src/lib.rs", "true"),
            ("pull_request", "docs/cmux-next-ios.md", "false"),
            ("pull_request", "cmux-tui/crates/acpmux/src/lib.rs", "false"),
            ("pull_request", "webviews/src/app.tsx", "false"),
            ("push", "docs/cmux-next-ios.md", "true"),
        ]
        for event, changed, want in cases:
            with self.subTest(event=event, changed=changed), tempfile.TemporaryDirectory() as tmp:
                git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
                subprocess.run(["git", "init", "-q", tmp], check=True)
                Path(tmp, "base.txt").write_text("base\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "base"], check=True)
                Path(tmp, changed).parent.mkdir(parents=True, exist_ok=True)
                Path(tmp, changed).write_text("change\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "change"], check=True)
                out = Path(tmp, "github_output")
                env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out),
                                                   "EVENT_NAME": event})
                subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]], cwd=tmp, env=env, check=True,
                               capture_output=True)
                self.assertIn(f"app_store_shelf={want}", out.read_text().splitlines())

    def test_spec_checks_run_on_every_head_whose_diff_reaches_the_spec(self):
        # #56203 (dd19a6ecf137, 2026-11-27) added the control event `client-disconnected-by` in server code and
        # merged with the spec inventory red: cmux-tui-spec.yml's `inventory` job skips a feat-cmux-next pull request
        # without `full-ci` (run 45977048802: `changes` and `inventory` skipped), the step table's linux job is
        # full-tier only, and the land ran the affected tier, so the check first ran after the merge. The cheap
        # spec and bindings checks run here instead, on every pull request head and push whose diff reaches what
        # they read (scripts/ci/spec_checks.py INPUTS), on our own runners, never a GitHub-hosted one.
        import os  # noqa: PLC0415
        import subprocess  # noqa: PLC0415
        import tempfile  # noqa: PLC0415

        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        jobs = workflow["jobs"]
        job = jobs["spec-checks"]
        self.assertIn("workflow-start-lint", job["needs"])
        self.assertIn("needs.workflow-start-lint.outputs.spec_checks != 'false'", job["if"])
        self.assertIn("!cancelled()", job["if"])
        # No land tier skip: a cheap head runs it (tests/test_head_tier.py KEEP_ON_EVERY_HEAD).
        self.assertNotIn("ready-to-land') && vars.CI_LAND_FULL_PER_PR", job["if"])
        # Own branches take the owned ctl-linux slots (#78308), named literally. The one variable read is the
        # overflow switch (#84377: a secret-free check on the packed slot waited in its hook for a pool machine while
        # the pool was full), with the ctl label as its fallback and no container while it is on: the one form
        # tests/test_ci_linux_runs_on_no_variable.py allows. Fork pull requests and other owners stay on
        # GitHub-hosted Ubuntu (Blacksmith retired, #68244).
        sys.path.insert(0, str(ROOT / "tests"))
        import workflow_jobs  # noqa: PLC0415

        values, unresolved = workflow_jobs.runs_on_values(job)
        self.assertEqual(values, {"ubuntu-24.04", "cmux-ctl-linux-x64"})
        self.assertEqual(unresolved, {"vars.CI_OVERFLOW_LINUX"})
        self.assertTrue(job["runs-on"].endswith("|| vars.CI_OVERFLOW_LINUX || 'cmux-ctl-linux-x64' }}"), job["runs-on"])
        self.assertIn("!vars.CI_OVERFLOW_LINUX && ", job["container"])
        runs = [s.get("run", "") for s in job["steps"]]
        self.assertIn("python3 -I tests/test_ci_spec_checks.py", runs)
        self.assertTrue(any('python3 -I scripts/ci/spec_checks.py run "${base[@]}"' in r and "--base HEAD^1" in r
                            for r in runs), runs)
        checkout = next(s for s in job["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertEqual(checkout["with"]["fetch-depth"], 2)  # the merge commit and its base, for the base rerun
        lint = jobs["workflow-start-lint"]
        self.assertEqual(lint["outputs"]["spec_checks"], "${{ steps.touched.outputs.spec_checks }}")
        lint_checkout = next(s for s in lint["steps"] if str(s.get("uses", "")).startswith("actions/checkout@"))
        self.assertIn("/scripts/ci/spec_checks.py", lint_checkout["with"]["sparse-checkout"].split())
        step = next(s for s in lint["steps"] if s.get("id") == "touched")
        cases = [
            ("pull_request", "cmux-tui/spec/events.md", "true"),
            ("pull_request", "cmux-tui/spec/sdk-schema.json", "true"),
            ("pull_request", "cmux-tui/bindings/go/raw/events.go", "true"),
            ("pull_request", "cmux-tui/crates/cmux-tui-core/src/server.rs", "true"),
            ("pull_request", "cmux-tui/crates/cmux-tui-core/src/server/client_kick.rs", "true"),
            ("pull_request", "cmux-tui/scripts/check-spec-inventory.py", "true"),
            ("pull_request", "scripts/ci/spec_checks.py", "true"),
            # #67711: the daemon capability checks read every crate's Rust, so any crate source routes.
            ("pull_request", "cmux-tui/crates/acpmux/src/lib.rs", "true"),
            ("pull_request", "cmux-tui/crates/acpmux/README.md", "false"),
            ("pull_request", "docs/cmux-next-ios.md", "false"),
            ("pull_request", "webviews/src/App.tsx", "false"),
            ("push", "docs/cmux-next-ios.md", "true"),
            # A server file moved out of the inputs: its old path routes (git diff detects the rename otherwise).
            ("pull_request", "rename:cmux-tui/crates/cmux-tui-core/src/server/kick.rs:cmux-tui/crates/kick/src/k.rs",
             "true"),
        ]
        # The ci-stable version of the router imports this sibling even for `route`.
        router_files = {
            name: (ROOT / "scripts/ci" / name).read_bytes()
            for name in ("spec_checks.py", "ci_process_tree.py")
        }
        for event, changed, want in cases:
            with self.subTest(event=event, changed=changed), tempfile.TemporaryDirectory() as tmp:
                git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
                subprocess.run(["git", "init", "-q", tmp], check=True)
                router_dir = Path(tmp, "scripts/ci")
                router_dir.mkdir(parents=True)
                for name, content in router_files.items():
                    (router_dir / name).write_bytes(content)
                moved = changed.split(":")[1:] if changed.startswith("rename:") else None
                body = "".join(f"fn f{i}() {{}}\n" for i in range(40))
                if moved:
                    Path(tmp, moved[0]).parent.mkdir(parents=True)
                    Path(tmp, moved[0]).write_text(body)
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "base"], check=True)
                if moved:
                    Path(tmp, moved[1]).parent.mkdir(parents=True)
                    subprocess.run(git + ["mv", moved[0], moved[1]], check=True)
                else:
                    Path(tmp, changed).parent.mkdir(parents=True, exist_ok=True)
                    Path(tmp, changed).write_text("change\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "change"], check=True)
                out = Path(tmp, "github_output")
                env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out),
                                                   "EVENT_NAME": event})
                subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]], cwd=tmp, env=env, check=True,
                               capture_output=True)
                self.assertIn(f"spec_checks={want}", out.read_text().splitlines())

    def test_a_pull_request_that_moves_the_ghostty_pin_checks_vt_link_graph(self):
        # static-checks is Tier A (skipped on a pull request into feat-cmux-next), so #65567 moved the ghostty-next
        # gitlink without regenerating vt-link-graph.json and nightly-next failed on it (run 46259745876). The route
        # step runs the same check on a pull request whose diff moves the pin or what the check reads.
        import os  # noqa: PLC0415
        import subprocess  # noqa: PLC0415
        import tempfile  # noqa: PLC0415

        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        lint = workflow["jobs"]["workflow-start-lint"]
        check = next(s for s in lint["steps"] if s.get("if") == "steps.touched.outputs.vt_link_graph == 'true'")
        static = next(s for s in workflow["jobs"]["static-checks"]["steps"]
                      if s.get("name") == "vt-link-graph.json is for the libghostty-vt gitlink")
        self.assertEqual(check["run"].replace("python3 -I ", "python3 "), static["run"])
        sparse = next(s for s in lint["steps"] if s.get("uses", "").startswith("actions/checkout@"))["with"]
        for path in ("/scripts/cmux-next/notices/check_ghostty_vt_notices.py",
                     "/scripts/cmux-next/notices/vt-link-graph.json",
                     "/cmux-tui/build-support/notices/ghostty/ghostty_vendored.py",
                     "/cmux-tui/crates/ghostty-vt-sys/build.rs"):
            self.assertIn(path, sparse["sparse-checkout"].split())
        step = next(s for s in lint["steps"] if s.get("id") == "touched")
        cases = [
            ("pull_request", "ghostty-next", "true"),
            ("pull_request", "ghostty", "true"),
            ("pull_request", "cmux-tui/crates/ghostty-vt-sys/build.rs", "true"),
            ("pull_request", "scripts/cmux-next/notices/vt-link-graph.json", "true"),
            ("pull_request", "scripts/cmux-next/notices/check_ghostty_vt_notices.py", "true"),
            ("pull_request", "ghostty-next-notes/README.txt", "false"),
            ("pull_request", "cmux-tui/crates/acpmux/src/lib.rs", "false"),
            ("push", "ghostty-next", "false"),
        ]
        for event, changed, want in cases:
            with self.subTest(event=event, changed=changed), tempfile.TemporaryDirectory() as tmp:
                git = ["git", "-C", tmp, "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
                subprocess.run(["git", "init", "-q", tmp], check=True)
                Path(tmp, "base.txt").write_text("base\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "base"], check=True)
                Path(tmp, changed).parent.mkdir(parents=True, exist_ok=True)
                Path(tmp, changed).write_text("change\n")
                subprocess.run(git + ["add", "-A"], check=True)
                subprocess.run(git + ["commit", "-qm", "change"], check=True)
                out = Path(tmp, "github_output")
                env = git_fixture_env.fixture_env({"PATH": os.environ["PATH"], "HOME": tmp, "GITHUB_OUTPUT": str(out),
                                                   "EVENT_NAME": event})
                subprocess.run(["bash", "-eo", "pipefail", "-c", step["run"]], cwd=tmp, env=env, check=True,
                               capture_output=True)
                self.assertIn(f"vt_link_graph={want}", out.read_text().splitlines())


def _available_cpus() -> int:
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = pathlib.Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, quota // period))
    except (OSError, ValueError):
        try:
            q = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            p = int(pathlib.Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if q > 0 and p > 0:
                cpus = min(cpus, max(1, q // p))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: reaps terminated fork workers
        raise
    else:
        pool.close()
        pool.join()  # bounded: reaps finished fork workers


def _run_case_worker(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    stream = io.StringIO()
    runner = unittest.TextTestRunner(stream=stream, verbosity=1)
    result = runner.run(suite)
    failures = [(str(t), tb) for t, tb in result.failures]
    errors = [(str(t), tb) for t, tb in result.errors]
    unexpected = [str(t) for t in result.unexpectedSuccesses]
    return (result.testsRun, len(result.skipped), len(result.expectedFailures), failures, errors, unexpected)


def _run_parallel_or_main() -> None:
    if (
        len(sys.argv) != 1
        or os.environ.get('TEST_CMUX_NEXT_GUARDS_ROUTE_SERIAL') == "1"
        or _available_cpus() <= 1
        or threading.active_count() != 1
        or multiprocessing.current_process().daemon
        or not hasattr(os, "fork")
    ):
        unittest.main()
        return

    loader = unittest.defaultTestLoader
    work = []
    for name, obj in list(globals().items()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
        ):
            for method_name in loader.getTestCaseNames(obj):
                work.append((name, method_name))

    if len(work) <= 1:
        unittest.main()
        return

    workers = min(len(work), min(_available_cpus(), 8))
    t0 = time.monotonic()
    total_run = 0
    total_skipped = 0
    total_expected_failures = 0
    all_failures = []
    all_errors = []
    all_unexpected = []
    with _managed_fork_pool(workers) as pool:
        for tests_run, skipped, exp_fail, failures, errors, unexpected in pool.imap_unordered(
            _run_case_worker, work, chunksize=1
        ):
            total_run += tests_run
            total_skipped += skipped
            total_expected_failures += exp_fail
            all_failures.extend(failures)
            all_errors.extend(errors)
            all_unexpected.extend(unexpected)

    elapsed = time.monotonic() - t0
    for kind, items in (("ERROR", all_errors), ("FAIL", all_failures)):
        for test_id, tb in items:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{kind}: {test_id}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb + "\n")
    for test_id in all_unexpected:
        sys.stderr.write("=" * 70 + "\n")
        sys.stderr.write(f"UNEXPECTED SUCCESS: {test_id}\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {elapsed:.3f}s\n\n")
    if all_failures or all_errors or all_unexpected:
        parts = []
        if all_failures:
            parts.append(f"failures={len(all_failures)}")
        if all_errors:
            parts.append(f"errors={len(all_errors)}")
        if total_skipped:
            parts.append(f"skipped={total_skipped}")
        if total_expected_failures:
            parts.append(f"expected failures={total_expected_failures}")
        if all_unexpected:
            parts.append(f"unexpected successes={len(all_unexpected)}")
        sys.stderr.write(f"FAILED ({', '.join(parts)})\n")
        sys.exit(1)
    infos = []
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_expected_failures:
        infos.append(f"expected failures={total_expected_failures}")
    if infos:
        sys.stderr.write(f"OK ({', '.join(infos)})\n")
    else:
        sys.stderr.write("OK\n")
    sys.exit(0)


if __name__ == "__main__":
    _run_parallel_or_main()
