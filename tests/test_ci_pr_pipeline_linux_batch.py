#!/usr/bin/env python3
"""cmux-next-pr-pipeline-linux-batch.yml runs every step of pr-pipeline.yml's linux job, and a pull request leaves the
steps only a whole-directory input or the pipeline's own files reach to it (ci/run run --job linux --pr-scope)."""
from __future__ import annotations

import copy
import json
import re
import sys
import unittest
from pathlib import Path

from functools import lru_cache

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402

# The batch's run step begins with this: cmux-next-daemon-tests has leg 7/7 to itself and runs on no other leg.
DAEMON = "cmux-next-daemon-tests"
PREFIX_START, PREFIX_END = "# " + DAEMON + " has leg 7/7", "# end of the legs' split\n"
PIPELINE = ROOT / ".github/workflows/pr-pipeline.yml"
BATCH = ROOT / ".github/workflows/cmux-next-pr-pipeline-linux-batch.yml"
POST_MERGE = ROOT / ".github/workflows/cmux-next-post-merge.yml"
MANIFEST = ROOT / ".github/post-merge-batch.json"


_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@lru_cache(maxsize=8)
def _load_yaml(path: Path) -> dict:
    return yaml.load(path.read_text(), Loader=_YAML_SAFE_LOADER)


def job_of(path: Path) -> dict:
    return _load_yaml(path)["jobs"]["linux"]


def table(steps: dict) -> ci_steps.Table:
    return ci_steps.parse({"jobs": {"linux": "l", "advisory": "a"},
                           "step": {name: {"job": "linux", "run": "true", **raw} for name, raw in steps.items()}})


class PrPipelineLinuxBatch(unittest.TestCase):
    def test_the_batch_job_has_the_pipeline_jobs_steps(self) -> None:
        want = copy.deepcopy(job_of(PIPELINE)["steps"])
        got = job_of(BATCH)["steps"]
        self.assertEqual(len(want), len(got))
        batch_sha = "${{ inputs.sha || github.sha }}"
        for w, g in zip(want, got):
            if w.get("uses", "").startswith("actions/checkout"):
                w["with"] = {"ref": batch_sha, **w["with"]}
            if w.get("name", "").startswith("Pool mirror: checkout"):
                # Both checkout routes use the requested commit for a batch or bisect probe.
                w["env"]["SHA"] = batch_sha
            if w.get("id") == "run":
                # The router's nightly gate (pr-pipeline's inputs.only, a step list) is the pull request's alone: the
                # batch's inputs.only names a job (a bisect probe's `linux`), so it runs every step instead.
                w["env"].pop("ROUTER_ONLY", None)
                # The pull request runs the pr tier (#55022); the batch, at the merged tip, the full tier.
                w["env"]["TIER"] = "full"
                w["run"] = re.sub(r"# The router's nightly gate.*?\nfi\n", "", w["run"], flags=re.S)
                # A batch leg's own bound: its alone budget and a margin, not the job's ceiling.
                w["timeout-minutes"] = 140
                # The batch alone budgets its alone steps (from the step's start) and rotates who goes first.
                w["env"]["CI_ALONE_BUDGET_MINUTES"] = "${{ vars.CI_PR_PIPELINE_LINUX_BATCH_ALONE_MINUTES || '120' }}"
                w["env"]["CI_ALONE_TURN"] = "${{ github.run_number }}"
                split = g["run"][g["run"].index(PREFIX_START):g["run"].index(PREFIX_END) + len(PREFIX_END)]
                w["run"] = ('[ "${CI_ALONE_BUDGET_MINUTES:-0}" -gt 0 ] && export CI_ALONE_DEADLINE=$(( $(date +%s)'
                            ' + CI_ALONE_BUDGET_MINUTES * 60 ))\n') + split + w["run"]
            if w.get("id") == "tooling-tests-base-red":
                # The batch runs on owned cmux-linux (it holds secrets), so its base-red read keeps the App token
                # first; the pull request's job may run on an overflow VM, which holds none, and reads the run token.
                w["env"] = {"GH_TOKEN": "${{ secrets.BASE_RED_READ_TOKEN || github.token }}",
                            "GH_TOKEN_FALLBACK": "${{ secrets.BASE_RED_READ_TOKEN && github.token || '' }}"}
            if w.get("name") == "Upload the fixit-compile patch":
                # Six legs upload under six names (an artifact name is one per run).
                w["with"]["name"] = "fixit-compile-${{ github.job }}-${{ strategy.job-index }}-${{ github.run_attempt }}"
            self.assertEqual(w, g, w.get("name"))

    def test_the_batch_runs_every_step_and_the_pull_request_its_scope(self) -> None:
        run = next(s for s in job_of(PIPELINE)["steps"] if s.get("id") == "run")
        self.assertIn("--pr-scope", run["run"])
        scope = run["env"]["CI_PR_PIPELINE_LINUX_PR_SCOPE"]
        # Only a pull request narrows; the batch's workflow_dispatch and workflow_call (from a dispatch) run all.
        self.assertIn("github.event_name == 'pull_request'", scope)
        self.assertIn("vars.CI_PR_PIPELINE_LINUX_PR_SCOPE", scope)
        self.assertTrue(scope.endswith("|| '0' }}"), scope)
        # Each leg is bounded by its run step (140 min) and setup, not pr-pipeline's 2880-minute ceiling.
        run_step = next(s for s in job_of(BATCH)["steps"] if s.get("id") == "run")
        self.assertLessEqual(run_step["timeout-minutes"] + 20, job_of(BATCH)["timeout-minutes"])
        self.assertLessEqual(job_of(BATCH)["timeout-minutes"], 180)
        self.assertEqual(job_of(BATCH)["permissions"], job_of(PIPELINE)["permissions"])

    def leg_command(self, shard: str, route: str | None) -> tuple[list[str], dict[str, str]]:
        """The `ci/run run` arguments leg SHARD ends up with, and its environment (ROUTE: what `ci/run route` prints,
        None when it fails)."""
        import subprocess
        import tempfile
        run = next(s for s in job_of(BATCH)["steps"] if s.get("id") == "run")["run"]
        with tempfile.TemporaryDirectory(prefix="batch-leg.") as d:
            work = Path(d, "work/cmux/cmux")
            (work / "ci").mkdir(parents=True)
            Path(d, "route").write_text(route or "")
            fake = work / "ci/run"
            fake.write_text('#!/usr/bin/env bash\nif [ "$1" = route ]; then '
                            + ('cat "$FAKE/route"; exit 0' if route is not None else "exit 1")
                            + '; fi\nprintf "%s\\n" "$@" > "$FAKE/args"\nenv > "$FAKE/env"\n')
            fake.chmod(0o755)
            env = {"PATH": "/usr/bin:/bin:/usr/local/bin", "HOME": d, "FAKE": d, "TIER": "full", "CI_RUN_SHARD": shard,
                   "CI_ALONE_BUDGET_MINUTES": "120", "GITHUB_WORKSPACE": str(work), "CI_PR_PIPELINE_LINUX_PR_SCOPE": "0"}
            done = subprocess.run(["bash", "-e", "-o", "pipefail", "-c", run], cwd=work, env=env, capture_output=True,
                                  text=True, timeout=60)
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            args = Path(d, "args").read_text().splitlines()
            got = dict(line.split("=", 1) for line in Path(d, "env").read_text().splitlines() if "=" in line)
            got["WORK"] = str(Path(d, "work"))
        return args, got

    def test_the_daemon_tests_have_a_large_leg_of_their_own(self) -> None:
        # Beside a sixth of the job's steps they were cut in 12 of 15 batches (2026-12-23 to 2026-12-25), so a batch
        # rarely had a verdict for them.
        route = json.dumps({"linux": ["a", DAEMON, "b"]})
        only = lambda args: re.split(r"[ ,]", args[args.index("--only") + 1])  # noqa: E731
        args, env = self.leg_command("7/7", route)
        self.assertEqual(only(args), [DAEMON])
        self.assertEqual(env.get("CI_RUN_SHARD"), "", "7/7 is not a share of the table: it must not reach ci/run")
        self.assertEqual(env["CARGO_HOME"], f"{env['WORK']}/.cargo-home", "the daemon gate's: its saved build fits no other")
        for shard in ("1/6", "2/6", "6/6"):
            args, env = self.leg_command(shard, route)
            self.assertEqual(only(args), ["a", "b"], shard)
            self.assertEqual(env["CI_RUN_SHARD"], shard)
        # A route that cannot be read runs the leg's whole share.
        args, env = self.leg_command("2/6", None)
        self.assertNotIn("--only", args)
        self.assertEqual(env["CI_RUN_SHARD"], "2/6")
        runs_on = job_of(BATCH)["runs-on"]
        self.assertIn("matrix.shard == '7/7' && 'cmux-need-build-l' || 'cmux-linux'", runs_on)
        self.assertIn(DAEMON, ci_steps.load().steps)

    def test_the_batch_is_seven_legs_a_probe_runs_one_of(self) -> None:
        job = job_of(BATCH)
        self.assertEqual(job["env"]["CI_RUN_SHARD"], "${{ matrix.shard }}")
        self.assertIn("startsWith(inputs.only, 'linux-')", job["if"])
        legs = job["strategy"]["matrix"]["shard"]
        for n in range(1, 7):
            self.assertIn(f"inputs.only == 'linux-{n}' && '[\"{n}/6\"]'", legs)
        self.assertIn("inputs.only == 'linux-7' && '[\"7/7\"]'", legs)
        self.assertIn('\'["1/6","2/6","3/6","4/6","5/6","6/6","7/7"]\')', legs)
        suite = json.loads(MANIFEST.read_text())["suites"]["pr-pipeline-linux"]
        self.assertIn("linux", suite["leg_probes"])

    def test_shards_split_the_job_whole_and_disjoint(self) -> None:
        t = ci_steps.load()
        names = {n for n, s in t.steps.items() if s.job == "linux"}
        owner = ci_steps.shard_of(t, "linux", 6)
        self.assertEqual(set(owner), names)
        self.assertEqual(set(owner.values()), set(range(1, 7)))
        for alone in (True, False):
            load = [sum(t.steps[n].timeout for n, i in owner.items() if i == k and t.steps[n].alone == alone
                        and not t.steps[n].remote) for k in range(1, 7)]
            # Longest first onto the lightest: no shard carries more than the lightest plus the longest step.
            longest = max(t.steps[n].timeout for n in names if t.steps[n].alone == alone and not t.steps[n].remote)
            self.assertLessEqual(max(load) - min(load), longest)

    def test_a_shard_runs_only_its_steps(self) -> None:
        t = table({"a": {"timeout": 900}, "b": {"timeout": 600}, "c": {"timeout": 300}, "d": {"alone": True}})
        owner = ci_steps.shard_of(t, "linux", 2)
        self.assertEqual(owner, {"a": 1, "b": 2, "c": 2, "d": 1})
        self.assertEqual(ci_steps.parse_shard(""), None)
        self.assertEqual(ci_steps.parse_shard("1/1"), None)
        self.assertEqual(ci_steps.parse_shard("2/6"), (2, 6))
        for bad in ("0/6", "7/6", "x", "2-6"):
            with self.assertRaises(ValueError):
                ci_steps.parse_shard(bad)
        import io
        out = io.StringIO()
        ci_steps.run_job(t, "linux", None, out=out, shard=(2, 2), only=["zz"])
        self.assertIn("Shard 2/2: 2 routed step(s)", out.getvalue())

    def test_a_legs_shard_does_not_reach_its_steps(self) -> None:
        # Batch 46332777249: a step's own test of `ci/run` read the leg's CI_RUN_SHARD and split its fixture job.
        import os
        from unittest import mock
        with mock.patch.dict(os.environ, {"CI_RUN_SHARD": "1/6"}), \
                mock.patch.object(ci_steps, "run_job", return_value=0) as run:
            ci_steps.main(["run", "--job", "linux", "--only", "zz"])
            self.assertNotIn("CI_RUN_SHARD", os.environ)
        self.assertEqual(run.call_args.kwargs["shard"], (1, 6))

    def test_the_post_merge_batch_calls_it(self) -> None:
        suite = json.loads(MANIFEST.read_text())["suites"]["pr-pipeline-linux"]
        self.assertEqual(suite["workflow"], BATCH.name)
        self.assertEqual(suite["paths"], [])
        jobs = _load_yaml(POST_MERGE)["jobs"]
        self.assertEqual(jobs["pr-pipeline-linux"]["uses"], f"./.github/workflows/{BATCH.name}")
        self.assertEqual(jobs["pr-pipeline-linux"]["permissions"], job_of(PIPELINE)["permissions"])
        self.assertIn("pr-pipeline-linux", jobs["judge"]["needs"])

    def test_the_batch_lays_the_ci_stable_overlay_on_every_event(self) -> None:
        # The post-merge batch is a workflow_call, never a pull_request: a lay gated on the pull request event left
        # the base run testing the checkout's own scripts/ci and tests/, which pull requests never see (RFD 0284).
        for path in (PIPELINE, BATCH):
            lays = [s for s in job_of(path)["steps"] if s.get("uses") == "./.github/actions/ci-infra-lay"]
            self.assertEqual([s["with"]["path"] for s in lays], ["scripts/ci", "tests"], path.name)
            for step in lays:
                self.assertNotIn("if", step, f"{path.name}: {step['name']}")

    def test_pr_scope_routes_by_named_inputs_only(self) -> None:
        t = table({
            "named": {"inputs": ["scripts/x.py", "web/**"]},
            "dir": {"inputs": ["web/**"]},
            "one-dir": {"inputs": ["scripts/*remote*"]},
            "kept": {"inputs": ["**"], "pr_scope": False},
        })
        self.assertEqual(ci_steps.route(t, ["web/a.ts"], pr_scope=True), {"linux": ["kept"]})
        self.assertEqual(ci_steps.route(t, ["web/a.ts"]), {"linux": ["named", "dir", "kept"]})
        self.assertEqual(ci_steps.route(t, ["scripts/x.py"], pr_scope=True), {"linux": ["named", "kept"]})
        self.assertEqual(ci_steps.route(t, ["scripts/a_remote_b"], pr_scope=True), {"linux": ["one-dir", "kept"]})
        # A change to the pipeline routes every step on the base, only its own steps on a pull request.
        self.assertEqual(ci_steps.route(t, ["ci/steps.toml"], pr_scope=True), {"linux": ["kept"]})
        self.assertEqual(ci_steps.route(t, ["ci/steps.toml"]), {"linux": ["named", "dir", "one-dir", "kept"]})
        # An unknown diff still routes every step.
        self.assertEqual(ci_steps.route(t, None, pr_scope=True), {"linux": ["named", "dir", "one-dir", "kept"]})

    def test_the_unix_only_scan_runs_on_a_pull_request_that_changes_a_windows_checked_crate(self) -> None:
        # unix-only-on-windows exists to name a unix-only use on the pull request, because the Windows cargo
        # check runs only after merge. Its inputs are whole-crate globs (`cmux-tui/crates/acpmux/**`), which
        # --pr-scope used to leave to the post-merge batch, so #82116 landed `std::os::unix` in an acpmux test
        # and the Windows check went red on feat-cmux-next (job 151167768835).
        t = ci_steps.load()
        for path in ("cmux-tui/crates/acpmux/src/store/write_if_changed.rs",
                     "cmux-tui/crates/cmux-tui-core/src/lib.rs", "cmux-tui/crates/cmux-host/src/main.rs"):
            with self.subTest(path=path):
                routed = ci_steps.route(t, [path], pr_scope=True, tier="pr")
                self.assertIn("unix-only-on-windows", routed.get("linux", []))

    def test_pr_scope_does_not_change_a_steps_result_key(self) -> None:
        a = table({"s": {"inputs": ["web/**"]}})
        b = table({"s": {"inputs": ["web/**"], "pr_scope": False}})
        args = ([], "tree", ["web/a.ts"], {})
        self.assertEqual(ci_steps.step_key(a.steps["s"], a, *args), ci_steps.step_key(b.steps["s"], b, *args))

    def test_the_security_steps_keep_their_whole_route(self) -> None:
        steps = ci_steps.load().steps
        self.assertFalse(steps["security-holes"].pr_scope)
        self.assertFalse(steps["cache-receipts"].pr_scope)

    def test_a_gate_on_the_pull_requests_own_diff_keeps_its_whole_route(self) -> None:
        # package-conventions-gate fails only on what the pull request adds (--pr); the batch has no pull request.
        table = ci_steps.load()
        self.assertFalse(table.steps["package-conventions-gate"].pr_scope)
        routed = ci_steps.route(table, ["ios/Sources/App.swift"], pr_scope=True).get("linux", [])
        self.assertIn("package-conventions-gate", routed)


if __name__ == "__main__":
    unittest.main()
