#!/usr/bin/env python3
"""The step table (ci/steps.toml) and its runner (scripts/ci/ci_steps.py).

Leo, 2026-11-13: "Few jobs on warm trees; the PR runs what base runs on the tree that lands. 267 jobs
per PR become one step table and at most 8 jobs; a landing train tests the merge result (3.81 base
reds per 100 landings today). Advisory steps run idle-class and never block."

This test holds two things:

  - the table: at most 8 jobs, and a step that does not block runs in the `advisory` job, class `idle`;
  - the runner: an advisory step's failure or timeout is a warning and the job passes; a blocking
    step's failure fails it; a label event runs only the steps that list the label; `--only` runs the
    named subset, skips a name the table lacks with a notice, and runs every routed step when empty;
  - the workflows: pr-body-checks.yml and pr-checks.yml each run their own advisory steps from the base.
"""

from __future__ import annotations

import atexit
import contextlib
from functools import lru_cache
import hashlib
import io
import json
import math
import multiprocessing
import os
import platform
import random
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import textwrap
import threading
import time
import unittest
import zipfile
from pathlib import Path
from unittest import mock

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


@lru_cache(maxsize=256)
def _safe_load_yaml_str(text: str):
    return yaml.load(text, Loader=_YAML_SAFE_LOADER)


def _safe_load_yaml(stream):
    if isinstance(stream, str):
        return _safe_load_yaml_str(stream)
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)
import http.server as _hs; _hs.HTTPServer.server_bind = lambda s: (_hs.socketserver.TCPServer.server_bind(s), setattr(s, "server_name", str(s.server_address[0])), setattr(s, "server_port", s.server_address[1])) and None  # no reverse DNS on bind, a macOS Local Network ask: tests/test_python_http_server_no_lookup.py

ROOT = Path(__file__).resolve().parents[1]
# pr-pipeline.yml linux job timeout: a ceiling, since ci/run bounds each step (PipelineTest).
LINUX_JOB_CEILING_MINUTES = 4320


def two_at_once(timeouts: list[int]) -> int:
    """The longest a job's shared steps can take on two workers (a 2 vCPU runner), whatever their order. Two limits
    hold, so the smaller one does: a step starts at the latest once the pairs before it ran at the longest timeout, and
    run_job hands the next step to the first free worker, so the last step to end started when at most half of the
    others was done. The pairs alone, as this was until 2026-12-25, are six times the linux job's shared steps: one
    1800 s step made each pair of the 220 count for 30 minutes."""
    longest = max(timeouts, default=0)
    return min(-(-len(timeouts) // 2) * longest, -(-(sum(timeouts) + longest) // 2))


def longest_run(steps: list) -> int:
    """Setup, the tools a routed step needs, the shared steps two at once, then each `alone` step by itself. A `remote`
    step runs beside all of them, on a thread of its own."""
    own = two_at_once([s.timeout for s in steps if not s.alone and not s.remote])
    own += sum(s.timeout for s in steps if s.alone)
    return ci_steps.SETUP_TIMEOUT + ci_steps.TOOL_TIMEOUT + max([own] + [s.timeout for s in steps if s.remote])


sys.path.insert(0, str(ROOT / "scripts" / "ci"))
sys.path.insert(0, str(ROOT / "tests"))
import gh_expressions  # noqa: E402
import ci_steps  # noqa: E402
import crate_results  # noqa: E402

_REAL_CI_STEPS_LOAD = ci_steps.load
_CACHED_DEFAULT_TABLE: ci_steps.Table | None = None


def _cached_ci_steps_load(path: Path = ci_steps.TABLE) -> ci_steps.Table:
    global _CACHED_DEFAULT_TABLE
    if path == ci_steps.TABLE:
        if _CACHED_DEFAULT_TABLE is None:
            _CACHED_DEFAULT_TABLE = _REAL_CI_STEPS_LOAD(path)
        return _CACHED_DEFAULT_TABLE
    return _REAL_CI_STEPS_LOAD(path)


def setUpModule() -> None:
    ci_steps.load = _cached_ci_steps_load


def tearDownModule() -> None:
    ci_steps.load = _REAL_CI_STEPS_LOAD
from test_ci_post_merge_checks import BASE, branch_matches, load_workflows, triggers  # noqa: E402

# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)


class WebTestsLandGateTest(unittest.TestCase):
    """The four web test shards are tier 2 (cmuxterm-hq RFD 0200 rollback rule): a landing head whose change reaches
    web/ runs them (land_gate); one that touches none of their inputs does not."""

    def test_web_change_routes_all_four_shards_at_land(self) -> None:
        t = ci_steps.load()
        routed = ci_steps.nightly_gate_steps(t, ["web/app/page.tsx"], ["linux"])
        for n in "1234":
            self.assertTrue(t.steps[f"web-tests-{n}"].land_gate, n)
            self.assertIn(f"web-tests-{n}", routed)

    def test_unrelated_change_routes_none(self) -> None:
        t = ci_steps.load()
        routed = ci_steps.nightly_gate_steps(t, ["cmux-tui/crates/x/src/lib.rs"], ["linux"])
        self.assertFalse([n for n in routed if n.startswith("web-tests-")])


class FastGateCheckPathsLandTest(unittest.TestCase):
    def test_fast_gate_registry_changes_run_the_check_at_land(self) -> None:
        table = ci_steps.load()
        step = "fast-gate-check-paths"
        # #65009 added a gate without listing its script. tt-check-paths caught it only after merge.
        for path in (
            "ci/steps.d/fast-gate-check-paths.toml",
            "scripts/ci/check-paths.txt",
            "scripts/ci/cmux_next_fast_gates.py",
            "scripts/ci/new_red_only.sh",
            "tests/test_check_paths.py",
        ):
            with self.subTest(path=path):
                self.assertIn(step, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        for path in ("webviews/src/app.ts", "scripts/ci/ios_fast_verdict.sh"):
            with self.subTest(path=path):
                self.assertNotIn(step, ci_steps.nightly_gate_steps(table, [path], ["linux"]))


class UiShellsScenesAndScaleFixtureHarnessStepMigrationTest(unittest.TestCase):
    def test_steps_route_and_workflows_skip_on_feat_cmux_next_prs(self) -> None:
        table = ci_steps.load()
        cases = (
            ("ui-shells-scenes", "Prototypes/UiLayerHost/Sources/UiGallery/Tour.swift",
             "cmux-next-ui-shells.yml", "scenes"),
            ("scale-fixture-harness", "scripts/cmux-next/scale-fixture-bench.py",
             "cmux-next-scale-fixture.yml", "harness"),
        )
        for step_name, probe_path, wf_name, job_name in cases:
            with self.subTest(step=step_name):
                step = table.steps[step_name]
                self.assertEqual(step.job, "linux")
                self.assertTrue(step.land_gate)
                self.assertIn(step_name, ci_steps.route(table, [probe_path], pr_scope=True).get("linux", []))
                self.assertIn(step_name, ci_steps.controller_land_gates(table, [probe_path]))
                self.assertNotIn(step_name, ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))
                wf = _safe_load_yaml((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
                self.assertIn("github.base_ref != 'feat-cmux-next'", str(wf["jobs"][job_name].get("if", "")))


class ControllerLandGatesTest(unittest.TestCase):
    """controller_land_gates is what feat-parity-check.sh land-gates runs at every landing head, label or not.
    cmux#75070 and #73232 changed cmux-next.yml without its structure test and landed on three controller checks that
    never ran it; 17 reds sat on the base until #75260."""

    def test_workflow_change_runs_its_structure_test(self) -> None:
        t = ci_steps.load()
        routed = ci_steps.controller_land_gates(t, [".github/workflows/cmux-next.yml"])
        self.assertIn("next-checks-structure", routed)
        for name in routed:
            step = t.steps[name]
            self.assertTrue(step.land_gate, name)
            self.assertNotEqual(step.tier, "push", name)
            self.assertFalse(step.remote, name)

    def test_tool_download_and_remote_steps_stay_with_the_linux_job(self) -> None:
        t = ci_steps.load()
        paths = ["web/app/page.tsx", "Sources/App.swift"]
        all_routed = set(ci_steps.nightly_gate_steps(t, paths, ("linux",)))
        routed = set(ci_steps.controller_land_gates(t, paths))
        held = {n for n in all_routed if t.steps[n].land_gate and (t.steps[n].tier == "push" or t.steps[n].remote)}
        self.assertTrue(held, "fixture must route a push or remote land gate")
        self.assertFalse(routed & held)

    def test_docs_change_routes_nothing(self) -> None:
        self.assertEqual(ci_steps.controller_land_gates(ci_steps.load(), ["docs/x.md"]), [])

    def test_spec_inventory_on_affected_landings(self) -> None:
        # #91536 added fs-changed in fs_watch.rs without discoverable stream metadata.
        table = ci_steps.load()
        gate = "cmux-tui-spec-inventory"
        producer = "cmux-tui/crates/cmux-tui-core/src/server/fs_watch.rs"
        metadata = "cmux-tui/spec/sdk-schema.json"
        outside = "cmux-tui/crates/unrelated/src/lib.rs"
        # feat-parity-check.sh uses git diff --no-renames: deletes keep their old path, moves report both.
        for paths in ([producer], [metadata], [producer, outside], [outside, metadata],
                      ["cmux-tui/crates/cmux-tui-hosts/src/machine_state_push.rs"],
                      ["cmux-tui/crates/cmux-tui-core/src/server.rs"], ["cmux-tui/spec/events.md"],
                      ["cmux-tui/bindings/styles/python.md"], ["cmux-tui/scripts/check-spec-inventory.py"],
                      ["cmux-tui/scripts/test_check_spec_inventory.py"]):
            with self.subTest(paths=paths):
                self.assertIn(gate, ci_steps.controller_land_gates(table, paths))
                self.assertIn(gate, ci_steps.route(table, paths, tier="pr", pr_scope=True)["linux"])
        for paths in ([], [outside], ["docs/x.md"]):
            self.assertNotIn(gate, ci_steps.controller_land_gates(table, paths))

    def test_spec_inventory_requires_a_green_tree(self) -> None:
        # The checker stops on the first error. Equal diagnostics on the base cannot excuse another broken event.
        step = ci_steps.load().steps["cmux-tui-spec-inventory"]
        self.assertEqual(step.run.strip().splitlines(), [
            "python3 cmux-tui/scripts/check-spec-inventory.py",
            "python3 cmux-tui/scripts/test_check_spec_inventory.py",
        ])

    def test_webviews_change_runs_the_webviews_checks_before_land(self) -> None:
        # Dec 8-10: #76215 (a :hover reveal in envQuickSection.css), #77774 (one in chief-editor.css) and #76935 (an
        # unbounded `files.map` in QueuedImages.tsx) merged with no ready-to-land label. webviews-checks was push tier,
        # so these label-free land gates left it out, and the fast gates defer it on a pull request: the check never
        # ran on any of them, and nine webviews checks read red on feat-cmux-next. A webviews change must start it here.
        table = ci_steps.load()
        for path in ("webviews/src/agent-session/acpmux/cloudOptions/envQuickSection.css",
                     "webviews/src/pages/home-channels/chief-editor.css",
                     "webviews/src/agent-session/acpmux/QueuedImages.tsx"):
            with self.subTest(path=path):
                self.assertIn("webviews-checks", ci_steps.controller_land_gates(table, [path]))

    def test_runner_label_change_runs_the_runner_set_test_before_land(self) -> None:
        # cmux#80765 changed 21 workflows' runs-on labels and tests/test_ci_runner_set.py and merged with that test red:
        # workflow-runner-guards, the step that runs it, was no land gate, so a landing head never started it, and
        # python-tests-reading-changes left it out past its time budget. Every feat-cmux-next lane then saw it red.
        # A runs-on change, the test or the spill rules it imports must start a land gate that runs it whole.
        table = ci_steps.load()
        test = "tests/test_ci_runner_set.py"
        for path in (".github/workflows/ci.yml", test, "scripts/ci/owned_linux_spill.py", "tests/fork_pool.py"):
            with self.subTest(path=path):
                runs = [n for n in ci_steps.controller_land_gates(table, [path]) if test in table.steps[n].run]
                self.assertTrue(runs, f"a change to {path} starts no land gate that runs {test}")


class LandGateStepsInThePrTierTest(unittest.TestCase):
    """A land_gate step runs whenever pr-pipeline's linux job runs a pull request's route, whatever its tier.

    cmux#70405 (73e50e22065c) deleted the composer status code and left 15 string keys no source names. Its landing
    head (f839fcd516c7, router run 46589799404) found the step table unreadable on the router's sparse checkout, so the
    router ran "the whole linux route" with no --only list; pr-pipeline.yml ran it as `--tier pr`, which left out every
    `tier = "push"` step, webviews-checks (land_gate, check:catalog-unused) among them. The pull request merged with
    that check never run, and feat-cmux-next's webviews checks were red until 8cdd738732d1. #71308, #71350 and #71301
    landed type errors the same way (web-typecheck is land_gate and push tier too)."""

    CULPRIT = [  # #70405's own change, as the router's changed-paths file lists it
        "webviews/src/agent-session/acpmux/ComposerStatusDot.tsx",
        "webviews/src/agent-session/acpmux/composerStatusModel.ts",
        "webviews/test/check-status-outside-dot.test.ts",
    ]

    def test_the_culprits_land_gate_steps_run_on_the_pr_tier(self) -> None:
        t = ci_steps.load()
        routed = ci_steps.route(t, self.CULPRIT, pr_scope=True, tier="pr").get("linux", [])
        self.assertIn("webviews-checks", routed)

    def test_every_routed_land_gate_step_is_in_the_pr_tier_route(self) -> None:
        t = ci_steps.load()
        gates = [s for s in t.steps.values() if s.land_gate and s.job == "linux"]
        self.assertTrue(any(s.tier == "push" for s in gates), "no push-tier land_gate step left to check")
        full = ci_steps.route(t, None, tier="full")
        pr = ci_steps.route(t, None, tier="pr")
        for step in gates:
            with self.subTest(step=step.name):
                self.assertEqual(step.name in pr.get(step.job, []), step.name in full.get(step.job, []))

    def test_a_push_tier_step_without_land_gate_stays_out_of_the_pr_tier(self) -> None:
        t = ci_steps.load()
        pr = ci_steps.route(t, None, tier="pr")
        plain = [s for s in t.steps.values() if s.tier == "push" and not s.land_gate]
        self.assertTrue(plain)
        for step in plain:
            with self.subTest(step=step.name):
                self.assertNotIn(step.name, pr.get(step.job, []))


class VmImagePinsLandGateTest(unittest.TestCase):
    """A change a web test reads runs that test on its landing head (vm-image-pins, land_gate). 11-28: #64653,
    #64833 and #63946 landed with every web check skipped, and vm-image-manifest / vm-image-cmux-vm-lock went red in
    the post-merge batch (fixed forward by #65143, #65271)."""

    CULPRITS = {
        "#64653": ["web/scripts/build-devbox-freestyle.ts", "web/scripts/devbox-image-common.ts",
                   "web/tests/vm-devbox-rebake.test.ts"],
        "#64833": ["cmux-tui/crates/cmux-host/src/linux/mod.rs", "web/services/vms/images/devbox/cmux-devbox-boot",
                   "web/tests/vm-devbox-identity.test.ts"],
        "#63946": ["cmux-tui/crates/cmux-rd-host/Cargo.toml"],
    }

    def test_each_culprit_routes_it_on_its_landing_head(self) -> None:
        t = ci_steps.load()
        for pr, paths in self.CULPRITS.items():
            with self.subTest(pr=pr):
                self.assertIn("vm-image-pins", ci_steps.nightly_gate_steps(t, paths, ["linux"]))


class GuardStepsReachedTest(unittest.TestCase):
    """A workflow or guard-script change runs the ci-guards.yml steps it reaches on its landing head
    (guard-steps-reached, land_gate). 11-28: #63625, #63940, #64168 and #64245 merged green with every
    cmux-next-guards.yml guard job skipped (land tier), and the push after each went red (run 46134168061)."""

    CULPRITS = {
        "#63940": [".github/workflows/bench-baselines-nightly.yml", "scripts/bench/baselines-upload.sh",
                   "scripts/bench/benchlib/baselines.py", "scripts/bench/cmux-bench", "tests/test_bench_baselines.py"],
        "#64168": [".github/workflows/cmux-next-hot-verify.yml", "scripts/ci/ui_proof_verdict.py",
                   "tests/test_ci_ui_proof_verdict.py"],
        "#64245": [".github/workflows/bench-baselines-nightly.yml", ".github/workflows/chief-evals.yml",
                   "tests/test_ci_gateway_jobs_on_linux.py"],
        "#63625": [".github/github-token-budget.json", ".github/workflows/cmux-next-hot-verify.yml",
                   ".github/workflows/ui-proof-stale-sweep.yml", "scripts/ci/ui_proof_verdict.py"],
    }

    def test_each_culprit_routes_the_reached_guards_on_its_landing_head(self) -> None:
        t = ci_steps.load()
        for pr, paths in self.CULPRITS.items():
            with self.subTest(pr=pr):
                self.assertIn("guard-steps-reached", ci_steps.nightly_gate_steps(t, paths, ["linux"]))
                self.assertIn("guard-steps-reached", ci_steps.route(t, paths, pr_scope=True, tier="pr")["linux"])

    def test_a_product_change_does_not_route_it(self) -> None:
        t = ci_steps.load()
        self.assertNotIn("guard-steps-reached",
                         ci_steps.nightly_gate_steps(t, ["webviews/src/app.ts", "cmux-tui/crates/x/src/lib.rs"]))

    def test_a_workflow_input_of_a_blocking_linux_step_survives_pr_scope(self) -> None:
        # `.github/workflows/**` is a whole-directory glob, so --pr-scope dropped the workflow guard steps for a
        # change to one workflow; the folder is flat, and `.github/workflows/*` names the same files.
        t = ci_steps.load()
        for step in t.steps.values():
            if step.job == "linux" and step.blocks and step.pr_scope and not step.nightly and not step.land_gate:
                with self.subTest(step=step.name):
                    self.assertNotIn(".github/workflows/**", step.inputs)

    # A pull-request step that --pr-scope can never route, with why it stays so. Its runs are left to the post-merge
    # batch, so a change to a file it reads merges untested: list one here only with the reason that is fine.
    NEVER_ON_A_PULL_REQUEST = {
        "swift-canary": "waits up to 25 min on the build fleet's Debug compile; swift-test-compile and the fleet's "
                        "app-debug compile cover a Swift change on the pull request (follow-up: route it by name)",
    }

    def test_every_pull_request_step_can_route_under_pr_scope(self) -> None:
        # #57511's --pr-scope routes a step only on its named inputs (no `**`). tooling-tests-1..5 (cmux-next-guards.yml
        # tooling-tests' tests, a job a pull request skips), generated-drift and cdn-user-agent listed only `**`
        # globs, so they ran on no pull request: a change to a file their tests read merged with them skipped
        # (hosted#1651's class). Such a step sets pr_scope = false (or names its inputs) to run on the pull request.
        t = ci_steps.load()
        dead = sorted(step.name for step in t.steps.values()
                      if step.job != "advisory" and step.tier != "push" and step.pr_scope and not step.nightly
                      and not step.land_gate and not step.inputs_from and step.inputs
                      and not any(ci_steps.named_input(glob) for glob in step.inputs))
        self.assertEqual(dead, sorted(self.NEVER_ON_A_PULL_REQUEST))
        self.assertIn("tooling-tests-1", ci_steps.route(t, ["art/manifest.json"], pr_scope=True, tier="pr")["linux"])

    # cmux-next-guards.yml jobs a feat-cmux-next pull request skips (no full-ci label), whose checks then run only
    # after merge. nightly-guards, release-notary and ci-guard-group run ci-guards.yml groups (guard_read_paths.py);
    # tooling-tests is tooling-tests-1..5; security-holes is the security-holes step.
    PR_SKIPPED_GUARD_JOBS = ("static-checks", "own-change-checks", "pinned-asset-store", "rust-notices-tree")
    # A script such a job runs that no step-table step runs, with why that is fine.
    GUARD_SCRIPT_NOT_ON_A_PULL_REQUEST = {
        "scripts/ci/receipt_input_key.py": "shadow receipts of the job itself, no check",
        "scripts/ci/toolchain-r2.sh": "toolchain restore, no check",
        "scripts/ci/user_visible_defaults.py": "warning only; it never fails the job",
        "tests/test_user_visible_defaults.py": "warning only; it never fails the job",
        "tests/test_webviews_no_duplicate_import_names.py": "cmux-next-compile-preflight.yml runs it on a pull request "
                                                            "whose change reaches a web bundle (pr-router.yml)",
        "scripts/cmux-next/check-pinned-assets.sh": "reads the R2 asset store, whose keys the step table's linux job "
                                                    "does not hold (pinned-asset-store, same-repo pushes)",
        "scripts/cmux-next/check-menu-actions.py": "base red until ComputerUseMenuBarExtra.swift's 4 inline rows move "
                                                   "to registered actions; then a step",
    }

    def test_a_guard_a_pull_request_skips_runs_its_scripts_on_the_pull_request(self) -> None:
        # hosted#1651's class: a change to what a skipped guard reads merged untested. Every script those jobs run is
        # a step-table step's too (routed on what it reads), or listed above with why not.
        workflow = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text(encoding="utf-8"))
        table = (ROOT / "ci/steps.toml").read_text(encoding="utf-8") + "".join(
            p.read_text(encoding="utf-8") for p in sorted((ROOT / "ci/steps.d").glob("*.toml")))
        script = re.compile(r"(?:scripts|tests|webviews/scripts)/[\w./-]+\.(?:py|sh|mjs|js)(?![\w.])")
        missing = set()
        for job in self.PR_SKIPPED_GUARD_JOBS:
            for step in workflow["jobs"][job].get("steps", []):
                for path in script.findall(step.get("run") or ""):
                    if path not in table and path not in self.GUARD_SCRIPT_NOT_ON_A_PULL_REQUEST:
                        missing.add(f"{job}: {path}")
        self.assertEqual(sorted(missing), [])


class EgressScanGuardsTest(unittest.TestCase):
    """A product change that adds an outbound host or egress site runs the privacy and egress registry tests on its
    landing head (egress-scan-guards, land_gate). 11-21..11-28: 5 fix-forwards (#57217, #58104, #58409, #59244,
    #57325) after Swift and Rust changes merged green with the ci-guards.yml `ci` group never run on their PR."""

    CULPRITS = {
        "#58409": ["cmux-tui/crates/cmux-no-checkout/src/github.rs"],
        "#57325": ["cmux-tui/crates/cmux-autocloud/src/login.rs",
                   "cmux-tui/crates/cmux-tui/src/cli/cloud_start_chat/direct.rs"],
        "#58104": ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileOnboarding/EmailSignIn.swift"],
        "#59244": ["Packages/Shared/CmuxEgress/Sources/CmuxEgress/EgressHosts.swift"],
        "webviews": ["webviews/src/app.ts"],
        "registry": ["docs/privacy.md"],
    }

    def test_each_culprit_routes_it_on_its_landing_head(self) -> None:
        t = ci_steps.load()
        for pr, paths in self.CULPRITS.items():
            with self.subTest(pr=pr):
                self.assertIn("egress-scan-guards", ci_steps.nightly_gate_steps(t, paths, ["linux"]))
                self.assertIn("egress-scan-guards", ci_steps.route(t, paths, pr_scope=True, tier="pr")["linux"])

    def test_the_runner_runs_every_registry_test_through_new_red_only(self) -> None:
        text = (ROOT / "scripts" / "ci" / "egress_scan_guards.sh").read_text()
        self.assertIn("new_red_only.sh", text)
        for name in ("test_outbound_hosts", "test_network_allowlist", "test_egress_gate", "test_egress_seeded"):
            with self.subTest(test=name):
                self.assertIn(name, text)
                self.assertTrue((ROOT / "tests" / f"{name}.py").is_file())

    def test_an_unrelated_change_does_not_route_it(self) -> None:
        t = ci_steps.load()
        self.assertNotIn("egress-scan-guards", ci_steps.nightly_gate_steps(t, ["docs/handbook/x.md", "ci/README.md"]))


class LiveRefStepsTest(unittest.TestCase):
    """A workflow change runs the ci-stable live_ref_steps.py --check on its pull request and landing head
    (live-ref-steps, land_gate). cmux#78083 (2026-12-11 03:15Z) added nightly.yml's nightly-handoff-gate job with a
    checkout and no live-ref step: ci-guards.yml's preflight check is in a group a feat-cmux-next pull request skips,
    so it merged green, and cmux-infra's main guard (the same check) went red on every main commit, holding ci-stable."""

    CULPRITS = {"#78083": [".github/workflows/nightly.yml"]}
    CHECK = "live_ref_steps.py --check .github/workflows/*.yml"

    def test_each_culprit_routes_it_on_the_pull_request_and_its_landing_head(self) -> None:
        t = ci_steps.load()
        for pr, paths in self.CULPRITS.items():
            with self.subTest(pr=pr):
                self.assertIn("live-ref-steps", ci_steps.route(t, paths, pr_scope=True, tier="pr")["linux"])
                self.assertIn("live-ref-steps", ci_steps.nightly_gate_steps(t, paths))

    def test_it_runs_the_ci_guards_check_through_new_red_only(self) -> None:
        step = ci_steps.load().steps["live-ref-steps"]
        self.assertTrue(step.blocks)
        self.assertIn("new_red_only.sh", step.run)
        self.assertIn(self.CHECK, step.run)
        # The step and ci-guards.yml's preflight run one command, so neither drifts from cmux-infra's main guard.
        self.assertIn(self.CHECK, (ROOT / ".github/workflows/ci-guards.yml").read_text(encoding="utf-8"))

    def test_checked_in_scripts_skip_the_remote_overlay_detector(self) -> None:
        step = ci_steps.load().steps["live-ref-steps"]
        exact_remote_anchor = r"grep -Eq '^[[:space:]]*-[[:space:]]*[*&]ci-infra-scripts[[:space:]]*$' .github/workflows/nightly.yml"
        self.assertIn(exact_remote_anchor, step.run)
        self.assertIn("ci-stable live-ref check is not applicable", step.run)

    def test_an_unrelated_change_does_not_route_it(self) -> None:
        t = ci_steps.load()
        self.assertNotIn("live-ref-steps", ci_steps.route(t, ["docs/x.md"], pr_scope=True, tier="pr").get("linux", []))


class RegistryRowGuardsTest(unittest.TestCase):
    """A change that adds a registry row's source without its row runs the row's guard on its landing head
    (registry-row-missing class, land_gate). 11-21 to 11-28: four selector-table reds (culprit e06d1661da88, a
    Sources-only change; cmux-next-crash-class's `**` Sources input drops under --pr-scope) and four settings-export
    reds (#51725, #54442; settings-published-keys was push tier and named no Swift settings source)."""

    CULPRITS = {
        "objc-selector-table": {
            "e06d1661da88": [
                "Packages/macOS/CmuxNext/Sources/CmuxNextBookmarks/UI/BookmarkEditView.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Dialog/CmuxDialogActionButton.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Dialog/CmuxDialogButtonLook.swift",
                "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/Dialog/CmuxDialogButtonView.swift",
            ],
        },
        "settings-published-keys": {
            "#51725": ["Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings",
                       "Packages/macOS/CmuxNext/Sources/CmuxNextAgentIntegrations/SettingsAgentTools.swift",
                       "schemas/settings/source/agent-defaults.json"],
            "#54442": ["Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Localizable.xcstrings"],
            "#52837": ["schemas/settings/published-keys.txt"],
        },
    }

    def test_each_culprit_routes_its_row_guard_on_its_landing_head(self) -> None:
        t = ci_steps.load()
        for step, culprits in self.CULPRITS.items():
            self.assertTrue(t.steps[step].land_gate, step)
            self.assertTrue(t.steps[step].blocks, step)
            for culprit, paths in culprits.items():
                with self.subTest(step=step, culprit=culprit):
                    self.assertIn(step, ci_steps.nightly_gate_steps(t, paths, ["linux"]))

    def test_a_product_change_does_not_route_them(self) -> None:
        t = ci_steps.load()
        routed = ci_steps.nightly_gate_steps(t, ["webviews/src/app.ts", "cmux-tui/crates/x/src/lib.rs"], ["linux"])
        for step in self.CULPRITS:
            self.assertNotIn(step, routed)

    def test_each_wraps_its_check_in_new_red_only(self) -> None:
        t = ci_steps.load()
        for step in self.CULPRITS:
            with self.subTest(step=step):
                self.assertIn("scripts/ci/new_red_only.sh", t.steps[step].run)
                self.assertIn("scripts/ci/new_red_only.sh", t.steps[step].inputs)


class SwiftTestCompileGateTest(unittest.TestCase):
    """A Swift change's test targets compile on its landing head (swift-test-compile, land_gate). Since 2026-11-21 no
    pull request into feat-cmux-next compiled a test target (fleet-test-compile.yml cut, then retired by #61890; swift
    test after merge), and 11-21..11-28 ten CmuxNext test targets stopped compiling on the base after their change
    merged green (cause compile-or-lint-slip). Each culprit below is the change's own Swift files."""

    CULPRITS = {
        "#54622": ["Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneView.swift",
                   "Packages/macOS/CmuxNext/Sources/CmuxNextDesign/DesignSettings.swift"],
        "#55279": ["Packages/macOS/CmuxNext/Sources/CmuxNextApps/Customization/CustomizeChatPage.swift",
                   "Packages/macOS/CmuxNext/Tests/CmuxNextAppsTests/CustomizeChatPageTests.swift"],
        "#53109": ["Packages/macOS/CmuxNext/Sources/CmuxNextAgentPane/AgentPaneGitHubRequest.swift",
                   "Packages/macOS/CmuxNext/Sources/CmuxNextCloud/API/CloudGitHubRepos.swift"],
        "#57696": ["Packages/macOS/CmuxNext/Package.swift",
                   "Packages/macOS/CmuxNext/Sources/CmuxNextMacScreen/CmuxRemote/CmuxRemoteService.swift"],
    }

    def test_each_culprit_routes_a_test_target_compile_on_its_landing_head(self) -> None:
        t = ci_steps.load()
        for pr, paths in self.CULPRITS.items():
            with self.subTest(pr=pr):
                self.assertIn("swift-test-compile", ci_steps.nightly_gate_steps(t, paths, ["linux"]))

    def test_every_macos_swift_source_reaches_a_landing_step_that_compiles_test_targets(self) -> None:
        # The class: a landing head that changes a macOS package's Swift (source or test) runs a step that builds the
        # test targets, not only the app. A step that compiles them reads the fleet's test-compile phase.
        t = ci_steps.load()
        compilers = {name for name, step in t.steps.items() if "--phase test-compile" in step.run}
        self.assertTrue(compilers, "no step reads the build fleet's test-target compile")
        for name in compilers:
            step = t.steps[name]
            self.assertTrue(step.land_gate and step.job in ("linux",) and step.blocks, name)
        dirs = sorted({p.parent.relative_to(ROOT).as_posix()
                       for p in (ROOT / "Packages" / "macOS").glob("*/Package.swift")})
        self.assertTrue(dirs)
        for package in dirs:
            for kind in ("Sources/X/A.swift", "Tests/XTests/A.swift"):
                path = f"{package}/{kind}"
                with self.subTest(path=path):
                    self.assertTrue(compilers & set(ci_steps.nightly_gate_steps(t, [path], ["linux"])))

    def test_a_non_swift_change_does_not_start_it(self) -> None:
        t = ci_steps.load()
        for path in ("webviews/src/app.ts", "cmux-tui/crates/acpmux/src/lib.rs", "Packages/macOS/CmuxNext/README.md"):
            with self.subTest(path=path):
                self.assertNotIn("swift-test-compile", ci_steps.nightly_gate_steps(t, [path], ["linux"]))

    def run_step(self, verdicts: dict[str, str], plan: str = "Packages/macOS/CmuxNext CmuxNextAppTests\n",
                 event: dict | None = None, seconds: int = 0):
        """Run the step's script in a two-commit repository whose plan and fleet reader are fakes; VERDICTS maps
        'head' and 'base' to the reader's word."""
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            env = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
                   "GIT_COMMITTER_EMAIL": "t@t", "CI_TOOLS": str(root / "tools"), "GITHUB_EVENT_PATH": ""}
            (root / "tools").mkdir()
            if event is not None:
                (root / "tools" / "event.json").write_text(json.dumps(event))
                env["GITHUB_EVENT_PATH"] = str(root / "tools" / "event.json")
            git = lambda *a: subprocess.run(["git", *a], cwd=root, env=env, check=True, capture_output=True)  # noqa: E731
            git("init", "-q")
            (root / "scripts" / "ci").mkdir(parents=True)
            (root / "scripts/ci/compile_test_plan.py").write_text(f"import sys\nsys.stdout.write({plan!r})\n")
            git("add", "-A")
            git("commit", "-qm", "base")
            base = git("rev-parse", "HEAD").stdout.decode().strip()
            words = {base: verdicts.get("base", "none")}
            (root / "a.swift").write_text("x\n")
            git("add", "-A")
            git("commit", "-qm", "head")
            head = git("rev-parse", "HEAD").stdout.decode().strip()
            words[head] = verdicts.get("head", "none")
            if event is not None:
                words[event["pull_request"]["head"]["sha"]] = verdicts.get("head", "none")
            (root / "scripts/ci/fleet_compile_result.py").write_text(textwrap.dedent(f"""
                import sys
                a = sys.argv
                assert a[a.index("--phase") + 1] == "test-compile" and a[a.index("--packages") + 1] == "CmuxNext"
                open({str(root / "tools" / "reads")!r}, "a").write(" ".join(a[1:]) + "\\n")
                print({words!r}[a[a.index("--sha") + 1]])
            """))
            run = ci_steps.load().steps["swift-test-compile"].run
            got = subprocess.run(["bash", "-c", f"SECONDS={seconds}\n{run}"], cwd=root, env=env, capture_output=True,
                                 text=True)
            reads = root / "tools" / "reads"
            got.reads = reads.read_text().splitlines() if reads.exists() else []
            return got

    def test_red_only_for_a_test_compile_red_the_base_does_not_have(self) -> None:
        cases = [({"head": "pass"}, 0), ({"head": "fail", "base": "pass"}, 1), ({"head": "fail", "base": "fail"}, 0),
                 ({"head": "fail", "base": "none"}, 0), ({"head": "none"}, 0), ({"head": "superseded"}, 0)]
        for verdicts, rc in cases:
            with self.subTest(verdicts=verdicts):
                got = self.run_step(verdicts)
                self.assertEqual(got.returncode, rc, got.stdout + got.stderr)
        self.assertEqual(self.run_step({"head": "fail", "base": "pass"}, plan="").returncode, 0)

    PR_EVENT = {"pull_request": {"number": 7, "head": {"sha": "f" * 40, "repo": {"full_name": "o/r"}}},
                "repository": {"full_name": "o/r"}}

    def test_a_pull_request_with_no_merge_commit_reads_no_base(self) -> None:
        # #48385's job 141189370856: no merge commit, so HEAD^1 was the head's own parent; its read held the job
        # until the step's 1800 s made it red, 31 min in.
        got = self.run_step({"head": "fail", "base": "pass"}, event=self.PR_EVENT)
        self.assertEqual(got.returncode, 0, got.stdout + got.stderr)
        self.assertIn("no base verdict is read", got.stdout)
        self.assertEqual(len(got.reads), 1, got.reads)

    def test_the_base_read_gets_only_the_time_the_step_has_left(self) -> None:
        # Bash's SECONDS keeps counting from 1000 in real time, so a loaded host reads 739 (base red, 11-30): the wait
        # is 740 less the whole seconds the run itself took, never more and never less.
        start = time.monotonic()
        got = self.run_step({"head": "fail", "base": "pass"}, seconds=1000)
        took = math.ceil(time.monotonic() - start)
        self.assertEqual(got.returncode, 1, got.stdout + got.stderr)
        base_read = got.reads[-1].split()
        wait = int(base_read[len(base_read) - 1 - base_read[::-1].index("--wait") + 1])
        self.assertIn(wait, range(740 - took, 741))
        late = self.run_step({"head": "fail", "base": "pass"}, seconds=1700)
        self.assertEqual(late.returncode, 0, late.stdout + late.stderr)
        self.assertIn("too little to read the base", late.stdout)
        self.assertEqual(len(late.reads), 1, late.reads)


class NightlyGateTest(unittest.TestCase):
    """A step-table step that mirrors a nightly step (`nightly`) runs on the landing head that changes its inputs, every
    input kept, so a check that stops the nightly fails the landing (Leo, 2026-11-27: "shouldn't a build check fail
    beforehand fast like fast-fail is useful ci all stuff"). The 11-27 causes: #59540 (an IJG-licensed crate through
    cmux-tui/Cargo.lock). #51044 (a duplicate webviews import) is the compile preflight's and #46903 (the shelf)
    is cmux-next-guards.yml app-store-shelf-pr's, both run on landing heads."""

    @classmethod
    def setUpClass(cls) -> None:
        if getattr(cls, "callees", None) is not None:
            return
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import head_tier
        import pr_router
        cls.router = pr_router
        cls.callees = pr_router.load_manifest()
        cls.affected = ("cheap", head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")

    @staticmethod
    def reading_parts(paths):
        # python-tests-reading-changes-1..4 route on the reads the laid router derives (scripts/ci/focused_tests.py,
        # its own detector tests/test_python_tests_reading_changes.py). The tip's router counts the folders a test
        # lists with `git ls-files -- DIRS` (#81989) and ci-stable's may not yet, so a scripts/ path routes the parts
        # under one and not the other: these expectations take the parts from the router that is laid, not a copy.
        t = ci_steps.load()
        return [n for n in ci_steps.nightly_gate_steps(t, paths) if n.startswith("python-tests-reading-changes-")]

    def landing(self, files, decided=None):
        event = {"action": "synchronize", "pull_request": {
            "draft": False, "labels": [{"name": "ready-to-land"}],
            "base": {"ref": "feat-cmux-next", "repo": {"full_name": "o/r"}},
            "head": {"ref": "lane/x", "repo": {"full_name": "o/r"}}}}
        decided = decided or self.affected
        start, why = self.router.route(event, self.callees, files, decided=decided)
        table = self.router.table_jobs_routed(self.callees, files, full=decided[0] == "full")
        return start, why, self.router.nightly_gate_table(self.callees, files, decided, start, table)

    def test_a_nightly_step_keeps_whole_directory_inputs_under_pr_scope(self) -> None:
        t = table('''
            [step.shelf]
            job = "linux"
            inputs = ["first-party-apps/**"]
            nightly = ["nightly.yml:shelf:Check"]
            run = "true"
            [step.plain]
            job = "linux"
            inputs = ["first-party-apps/**"]
            run = "true"
        ''')
        paths = ["first-party-apps/notes/app.ts"]
        self.assertEqual(ci_steps.route(t, paths, pr_scope=True), {"linux": ["shelf"]})
        self.assertEqual(ci_steps.nightly_gate_steps(t, paths), ["shelf"])
        self.assertEqual(ci_steps.nightly_gate_steps(t, ["docs/x.md"]), [])
        for bad in ('nightly = ["shelf:Check"]', 'nightly = [3]'):
            with self.subTest(bad=bad), self.assertRaisesRegex(ci_steps.TableError, "nightly"):
                table(f'[step.a]\njob = "linux"\n{bad}\nrun = "true"')

    def test_a_land_gate_step_runs_on_a_landing_head_with_every_input(self) -> None:
        t = table('''
            [step.typecheck]
            job = "linux"
            inputs = ["web/**/*.ts"]
            land_gate = true
            run = "true"
            [step.plain]
            job = "linux"
            inputs = ["web/**/*.ts"]
            run = "true"
        ''')
        paths = ["web/tests/x.test.ts"]
        self.assertEqual(ci_steps.route(t, paths, pr_scope=True), {"linux": ["typecheck"]})
        self.assertEqual(ci_steps.nightly_gate_steps(t, paths), ["typecheck"])
        self.assertEqual(ci_steps.nightly_gate_steps(t, ["docs/x.md"]), [])
        for bad in ('land_gate = "yes"', 'land_gate = true\nblocks = false\nclass = "idle"'):
            with self.subTest(bad=bad), self.assertRaisesRegex(ci_steps.TableError, "land_gate"):
                table(f'[step.a]\njob = "linux"\n{bad}\nrun = "true"')

    def test_a_landing_head_that_touches_web_ts_runs_web_typecheck(self) -> None:
        # cmux#61511: a web test file with type errors landed on the affected tier, pr-pipeline.yml never ran, and
        # web-typecheck stayed red on feat-cmux-next until #62788.
        start, why, (jobs, only) = self.landing(["web/tests/vm-image-pin-cmux-tui.test.ts"])
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("runs only web-typecheck", why["pr-pipeline.yml"])
        # No python-tests-reading-changes: only this test spells the file, as data, and a path spelled as data is
        # not a read (scripts/ci/focused_tests.py, #76039).
        # The web test shards read web/ too (#67105).
        self.assertEqual((jobs, only), (["linux"], ["web-typecheck", "web-tests-1", "web-tests-2", "web-tests-3", "web-tests-4"]))
        start, why, (jobs, only) = self.landing(["docs/x.md"])
        self.assertNotIn("web-typecheck", only)

    def test_a_workflow_change_runs_the_workflow_shape_guards_on_the_pr_and_the_landing_head(self) -> None:
        # cmux#58713 (a repeated env block), #57363 and a runs-on without its JIT label each went red only on the
        # feat-cmux-next push: ci-guards.yml's ci group, which reads every workflow, never ran on the pull request.
        t = ci_steps.load()
        paths = [".github/workflows/web-bundle-matrix.yml"]
        self.assertIn("ci-workflow-shape-guards", ci_steps.route(t, paths, pr_scope=True)["linux"])
        self.assertIn("ci-workflow-shape-guards", ci_steps.nightly_gate_steps(t, paths))
        self.assertNotIn("ci-workflow-shape-guards", ci_steps.route(t, ["docs/x.md"], pr_scope=True).get("linux", []))
        run = t.steps["ci-workflow-shape-guards"].run
        for test in ("workflows_have_no_repeated_keys", "write_token_jit_label", "no_shallow_dev_fetch"):
            self.assertIn(test, run)

    def test_a_landing_head_that_changes_the_vm_openapi_runs_the_sdk_codegen_check(self) -> None:
        # cmux#63748 and cmux#64283 changed workers/cmux-vm/openapi.json without regenerating the committed clients;
        # cmux-vm-sdk and cmux-vm-clients-rust are push tier, so `cmux VM clients / rust` and `/ sdk` went red on
        # feat-cmux-next (from 25d38e9da) until cmux#64493 regenerated them.
        start, why, (jobs, only) = self.landing(["workers/cmux-vm/openapi.json"])
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("cmux-vm-sdk", only)
        start, why, (jobs, only) = self.landing(["docs/x.md"])
        self.assertNotIn("cmux-vm-sdk", only)

    def test_a_source_change_runs_the_next_checks_guards_on_the_pull_request(self) -> None:
        # 11-27 base tier run 46080642938: state roots, the FFI caller ratchet and the base-red classifier went red on
        # the feat-cmux-next tip after green merges. Their sources were whole-directory globs, which --pr-scope never
        # routes, so a Swift, Rust, webviews or workflow pull request ran none of them before merge.
        t = ci_steps.load()
        for paths, want in (
                (["Packages/macOS/CmuxNext/Sources/A.swift"], ["next-ffi-caller-ratchet", "next-state-roots"]),
                (["cmux-tui/crates/x/src/lib.rs"], ["next-state-roots"]),
                (["webviews/src/a.tsx"], ["next-state-roots"]),
                # 11-29: #57226's merge left duplicate rows in the Classic ids baseline (read by check-state-roots.sh)
                # and no landing head ran the check, since the baseline was not an input.
                (["scripts/cmux-next/classic-ids-baseline.tsv"], ["next-state-roots"]),
                (["scripts/cmux-next/state-roots-baseline.tsv"], ["next-state-roots"]),
                (["cmux-tui/crates/x/include/x.h"], ["next-ffi-caller-ratchet"]),
                ([".github/workflows/x.yml"], ["next-base-red-classifier"]),
                (["webviews/src/a.test.tsx"], []),
                (["docs/x.md"], []),
                (["Cargo.lock"], [])):
            with self.subTest(paths=paths):
                names = ("next-state-roots", "next-ffi-caller-ratchet", "next-base-red-classifier")
                self.assertEqual(sorted(n for n in ci_steps.nightly_gate_steps(t, paths) if n in names), want)
                self.assertEqual(sorted(n for n in ci_steps.route(t, paths, pr_scope=True).get("linux", [])
                                        if n in names), want)

    def test_a_workflow_change_runs_the_checks_job_structure_tests_on_the_pull_request(self) -> None:
        # Retro r9360bd7c: #61222 changed runner labels in .github/runners.json and 25 workflows, merged green with the
        # cmux-next.yml checks job skipped, and "Checks job structure" went red on the base tier (run 46069210764).
        t = ci_steps.load()
        for paths in ([".github/runners.json", ".github/workflows/cmux-next.yml"],
                      [".github/workflows/nightly.yml"],
                      ["tests/test_cmux_next_checks_workflow.py"],
                      ["scripts/ci/cmux-next-slow-checks.txt"]):
            with self.subTest(paths=paths):
                self.assertIn("next-checks-structure", ci_steps.route(t, paths, pr_scope=True)["linux"])
                self.assertIn("next-checks-structure", ci_steps.nightly_gate_steps(t, paths))
        for paths in (["docs/x.md"], ["Packages/macOS/CmuxNext/Sources/A.swift"], ["webviews/src/a.tsx"]):
            with self.subTest(paths=paths):
                self.assertNotIn("next-checks-structure", ci_steps.route(t, paths, pr_scope=True).get("linux", []))
        run = t.steps["next-checks-structure"].run
        self.assertIn("new_red_only.sh", run)
        self.assertIn("checks-structure", run)
        self.assertIn("cmux-next-slow-checks.txt", run)

    def test_the_table_maps_the_nightly_causes(self) -> None:
        steps = ci_steps.load().steps
        # scripts/cmux-next/* also feeds the pre-push hook's fixtures (web-lint-hook-tests, whose nightly twin is the
        # webview checks), so a script there names both causes.
        # #70993's paths linked three crates OWN_CRATES did not name into cmux-rd, and release.py is the gate
        # rust-notices runs for it (cmux-rd's license gate).
        for name, paths in ((["rust-notices"], ["cmux-tui/Cargo.lock"]),
                            (["web-lint-hook-tests", "rust-notices"],
                             ["scripts/cmux-next/generate-third-party-notices.sh"]),
                            (["rust-notices"], ["cmux-tui/crates/cmux-hub-host/Cargo.toml",
                                                "cmux-tui/crates/cmux-rd-host/Cargo.lock"]),
                            (["rust-notices"], ["cmux-tui/crates/cmux-rd-host/scripts/release.py"])):
            with self.subTest(paths[0]):
                self.assertTrue(all(steps[n].nightly for n in name))
                # The land_gate steps a path also routes run beside the nightly's (next-state-roots scans
                # scripts/cmux-next/*.sh for Classic ids): only
                # the steps with a nightly twin are the nightly's causes.
                self.assertEqual([n for n in ci_steps.nightly_gate_steps(ci_steps.load(), paths)
                                  if steps[n].nightly], name)
        # The step those paths route runs cmux-rd's license gate for both Linux targets.
        run = steps["rust-notices"].run
        self.assertIn("crates/cmux-rd-host/scripts/release.py license-gate", run)
        for target in ("x86_64-unknown-linux-gnu", "aarch64-unknown-linux-gnu"):
            self.assertIn(target, run)

    def test_a_storage_key_change_runs_the_persisted_formats_registry_on_the_pr_and_the_landing_head(self) -> None:
        # cmux#57474 (cmux.acpmux.modelPickerOrder), #62806 (two newTab keys) and #54956 added a webviews storage key
        # with no [[storage_key]] entry and went red only on the feat-cmux-next push: under --pr-scope only the
        # checker's own files routed the step.
        t = ci_steps.load()
        for paths in (["webviews/src/agent-session/acpmux/newtab/projectListStore.ts"],
                      ["cmux-tui/crates/acpmux/src/store.rs"],
                      ["Packages/macOS/CmuxNext/Sources/CmuxNextSettings/Settings.swift"]):
            with self.subTest(paths=paths):
                self.assertIn("persisted-formats", ci_steps.route(t, paths, pr_scope=True)["linux"])
                self.assertIn("persisted-formats", ci_steps.nightly_gate_steps(t, paths))
        self.assertNotIn("persisted-formats", ci_steps.route(t, ["docs/x.md"], pr_scope=True).get("linux", []))
        run = t.steps["persisted-formats"].run
        self.assertIn("new_red_only.sh", run)
        self.assertIn("scripts/ci/new_red_only.sh", t.steps["persisted-formats"].inputs)

    def test_startup_timings_unit_gate_routes_its_own_inputs(self) -> None:
        table = ci_steps.load()
        name = "cmux-startup-timings-unit"
        step = table.steps[name]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate and step.blocks and step.alone)
        self.assertIn("cargo test --locked -p cmux-startup-timings --lib", step.run)
        for path in ("cmux-tui/crates/cmux-startup-timings/Cargo.toml",
                     "cmux-tui/crates/cmux-startup-timings/src/lib.rs",
                     "cmux-tui/crates/cmux-startup-timings/src/startup_timings_tests.rs",
                     "cmux-tui/crates/cmux-startup-timings/src/restore_progress.rs",
                     "cmux-tui/crates/cmux-startup-timings/src/restore_progress_tests.rs",
                     "cmux-tui/crates/cmux-tui-core/src/startup_timings.rs",
                     "cmux-tui/crates/cmux-tui-core/src/restore_progress.rs",
                     "cmux-tui/crates/cmux-tui-core/src/restore_progress_tests.rs",
                     "cmux-tui/rust-toolchain.toml", "cmux-tui/.cargo/config.toml",
                     "ci/steps.d/cmux-startup-timings-unit.toml"):
            with self.subTest(path=path):
                self.assertIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        for path in ("docs/x.md", "cmux-tui/crates/cmux-tui-core/src/mux.rs"):
            self.assertNotIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))

    def test_acpmux_client_gate_routes_client_and_list_records(self) -> None:
        table = ci_steps.load()
        name = "acpmux-client-unit"
        step = table.steps[name]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate and step.blocks and step.alone)
        self.assertEqual(set(step.needs), {"rust"})
        self.assertIn("cargo test --locked -p acpmux-client --lib --test ffi", step.run)
        self.assertIn("--features tokio", step.run)
        for path in ("cmux-tui/crates/acpmux-client/src/lib.rs",
                     "cmux-tui/crates/acpmux-client/tests/ffi.rs",
                     "cmux-tui/crates/acpmux-list-types/src/lib.rs",
                     "cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock",
                     "cmux-tui/rust-toolchain.toml", "cmux-tui/.cargo/config.toml",
                     ".cargo/config.toml", "ci/steps.d/acpmux-client-unit.toml"):
            with self.subTest(path=path):
                self.assertIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        for path in ("docs/x.md", "cmux-tui/crates/acpmux/src/lib.rs",
                     "cmux-tui/crates/cmux-view-rows/src/lib.rs"):
            self.assertNotIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))

    def test_view_rows_unit_gate_routes_its_crate_and_build_inputs(self) -> None:
        table = ci_steps.load()
        name = "cmux-view-rows-unit"
        step = table.steps[name]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate and step.blocks and step.alone)
        self.assertEqual(set(step.needs), {"rust"})
        self.assertIn("cargo test --locked -p cmux-view-rows --lib", step.run)
        for path in ("cmux-tui/crates/cmux-view-rows/src/lib.rs",
                     "cmux-tui/crates/cmux-view-rows/tests/nested/case.rs",
                     "cmux-tui/crates/cmux-view-rows/Cargo.toml",
                     "cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock",
                     "cmux-tui/rust-toolchain.toml", "cmux-tui/.cargo/config.toml",
                     ".cargo/config.toml", "ci/steps.d/cmux-view-rows-unit.toml"):
            with self.subTest(path=path):
                self.assertIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        for path in ("docs/x.md", "cmux-tui/crates/acpmux/src/lib.rs"):
            self.assertNotIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))

    def test_computer_use_macos_check_routes_the_screen_helper_sources(self) -> None:
        # #85807 broke cmux-computer-use's macOS compile with no check reading it; the nightly shipped without
        # its Screen Sharing helper. The landing head now checks the crate for aarch64-apple-darwin.
        table = ci_steps.load()
        name = "computer-use-macos-check"
        step = table.steps[name]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate and step.blocks and step.alone)
        self.assertEqual(set(step.needs), {"rust"})
        self.assertIn("cargo check --locked -p cmux-computer-use --lib --target aarch64-apple-darwin", step.run)
        for path in ("cmux-tui/crates/cmux-computer-use/src/platform/macos/actions/hand_back.rs",
                     "cmux-tui/crates/cmux-computer-use/src/platform/macos/mod.rs",
                     "cmux-tui/crates/cmux-computer-use/Cargo.toml",
                     "cmux-tui/Cargo.lock", "ci/steps.d/computer-use-macos-check.toml"):
            with self.subTest(path=path):
                self.assertIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        for path in ("docs/x.md", "cmux-tui/crates/cmux-view-rows/src/lib.rs"):
            self.assertNotIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))

    def test_computer_use_lib_gate_routes_its_crate_and_build_inputs(self) -> None:
        # No PR or base job ran the cmux-computer-use library tests on Linux, so five went red on base unseen.
        table = ci_steps.load()
        name = "cmux-computer-use-lib"
        step = table.steps[name]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate and step.blocks and step.alone)
        self.assertEqual(set(step.needs), {"rust"})
        self.assertIn("cargo test --locked -p cmux-computer-use --lib", step.run)
        for path in ("cmux-tui/crates/cmux-computer-use/src/engine.rs",
                     "cmux-tui/crates/cmux-computer-use/src/engine_tests.rs",
                     "cmux-tui/crates/cmux-computer-use/Cargo.toml",
                     "cmux-tui/Cargo.toml", "cmux-tui/Cargo.lock",
                     "cmux-tui/rust-toolchain.toml", "cmux-tui/.cargo/config.toml",
                     ".cargo/config.toml", "ci/steps.d/cmux-computer-use-lib.toml"):
            with self.subTest(path=path):
                self.assertIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        for path in ("docs/x.md", "cmux-tui/crates/cmux-view-rows/src/lib.rs"):
            self.assertNotIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))

    def test_the_links_turn_tests_run_on_linux_with_their_driver_on(self) -> None:
        # tests/turn.rs and tests/dlink_turn.rs are cfg(unix), and the one step with `net` on ran on Windows.
        table = ci_steps.load()
        name = "cmux-rd-link-net"
        step = table.steps[name]
        self.assertEqual(step.job, "linux")
        self.assertTrue(step.land_gate and step.blocks)
        self.assertIn("cargo test --locked -p cmux-rd-link --features net", step.run)
        for path in ("cmux-tui/crates/cmux-rd-link/src/lib.rs", "cmux-tui/crates/cmux-rd-link/tests/turn.rs",
                     "cmux-tui/crates/cmux-rd-proto/src/lib.rs", "cmux-tui/crates/cmux-transport/src/lib.rs",
                     "cmux-tui/Cargo.lock", "ci/steps.d/cmux-rd-link-net.toml"):
            with self.subTest(path=path):
                self.assertIn(name, ci_steps.nightly_gate_steps(table, [path], ["linux"]))
        self.assertNotIn(name, ci_steps.nightly_gate_steps(table, ["cmux-tui/crates/cmux-view-rows/src/lib.rs"], ["linux"]))

    def test_a_landing_head_runs_only_the_nightly_steps_it_routes(self) -> None:
        start, why, (jobs, only) = self.landing(["cmux-tui/Cargo.lock", "web/app/page.tsx"])
        self.assertIn("pr-pipeline.yml", start)
        # Cargo.lock reaches the iOS FFI too: the ios fast verdict starts the pipeline and the reason names both.
        self.assertIn("nightly gate", why["pr-pipeline.yml"])
        self.assertEqual(jobs, ["linux"])
        # page.tsx routes web-typecheck and the web test shards (#67105), `land_gate` steps; a plain web step
        # (web-lint) stays off.
        # The idle daemon tests (cmux-next-idle-wakeups) read Cargo.lock but are tier B since 2026-11-28: post-merge.
        # The iPhone link's key-to-echo budget (ios-link-echo-budget, #68345) is land_gate and reads the cmux-tui crates.
        # shell-guards-reading-changes (#70777) is land_gate too: a ci-guards.yml shell guard reads Cargo.lock
        # (ci/shell-guard-reads.txt, its `inputs_from`).
        self.assertEqual(only, ["web-typecheck", "web-tests-1", "web-tests-2", "web-tests-3", "web-tests-4", "rust-notices",
                                "acpmux-client-unit", "android-parity", "cmux-computer-use-lib", "cmux-next-tui-apps", "cmux-next-tui-extracted-crates", "cmux-rd-link-net", "cmux-view-rows-unit", "computer-use-macos-check", "ios-link-echo-budget", "python-tests-reading-changes-1", "python-tests-reading-changes-2", "python-tests-reading-changes-3", "python-tests-reading-changes-4",
                                "session-move-tests", "shell-guards-reading-changes", "phone-speed-icount"])
        # A .sh file also routes three land_gate steps from ci/steps.d: bash32-scripts (#71998, inputs **/*.sh),
        # shell-guards-reading-changes (#70777: a ci-guards.yml shell guard reads this script) and, for one under
        # scripts/, shell-no-here-strings (inputs scripts/**/*.sh).
        sh = "scripts/cmux-next/generate-third-party-notices.sh"
        start, why, (jobs, only) = self.landing([sh])
        gates = ["next-state-roots", "web-lint-hook-tests", "rust-notices", "bash32-parse", "bash32-scripts", *self.reading_parts([sh]),
                 "shell-guards-reading-changes", "shell-no-here-strings"]
        self.assertIn(f"nightly gate: runs only {', '.join(gates)}", why["pr-pipeline.yml"])
        self.assertEqual((jobs, only), (["linux"], gates))

    def test_a_webviews_only_landing_head_runs_the_webviews_checks(self) -> None:
        # cmux#57668's files (2026-11-28 00:10Z): a webviews-only landing head on the affected tier. Before, it routed
        # only persisted-formats, next-state-roots and webviews-typecheck; ci-web's react-apps-check (the only other
        # place check:* ran) skips a cheap head, so its new raw buttons first reddened the post-merge batch.
        files = ["webviews/src/agent-session/acpmux/ManagedBannerDesigns.gallery.tsx",
                 "webviews/src/agent-session/acpmux/ManagedBannerDesigns.tsx",
                 "webviews/src/agent-session/acpmux/managedBanner.css"]
        start, why, (jobs, only) = self.landing(files)
        self.assertIn("pr-pipeline.yml", start)
        self.assertEqual(jobs, ["linux"])
        self.assertIn("webviews-checks", only)
        self.assertIn("webviews-checks", why["pr-pipeline.yml"])
        # A string catalog alone (check:catalog-keys) and the protocol spec route it too; a web/ page does not.
        for other in (["Packages/macOS/CmuxNext/Sources/CmuxNext/Resources/Localizable.xcstrings"],
                      ["cmux-tui/crates/acpmux/spec/protocol.md"]):
            with self.subTest(other=other):
                self.assertIn("webviews-checks", self.landing(other)[2][1])
        self.assertNotIn("webviews-checks", self.landing(["web/app/page.tsx"])[2][1])
        step = ci_steps.load(ci_steps.TABLE).steps["webviews-checks"]
        self.assertIn("--base", step.run)
        self.assertIn("--skip typecheck", step.run)
        self.assertEqual(step.tier, "pr", "the label-free land gates run it at every landing head (controller_land_gates)")

    def test_hook_tests_keep_their_gate_without_spending_the_typecheck_timeout(self) -> None:
        table = ci_steps.load()
        hooks = table.steps["web-lint-hook-tests"]
        types = table.steps["webviews-typecheck"]
        self.assertIn("tests/unittest_shard.py", hooks.inputs)
        with tempfile.TemporaryDirectory() as directory:
            fixture = Path(directory) / "tests/test_web_lint_prepush.py"
            fixture.parent.mkdir()
            fixture.write_text(
                "import sys\n"
                "assert sys.argv[1] == '--shard'\n"
                "print(sys.argv[2])\n"
                "sys.exit(1 if sys.argv[2] == '2/3' else 0)\n",
                encoding="utf-8",
            )
            result = subprocess.run(["bash", "-ec", hooks.run], cwd=directory, text=True, capture_output=True, timeout=30)
            self.assertEqual(sorted(result.stdout.splitlines()), ["1/3", "2/3", "3/3"], result.stderr)
            self.assertNotEqual(result.returncode, 0, "a failed shard must fail the hook gate")
        self.assertNotIn("test_web_lint_prepush.py", types.run)
        self.assertIn("bun run typecheck", types.run)
        # A pull request is charged only the type errors its merge adds (the merge parent's are the base's); a push
        # keeps the plain check so the base tier's own verdict stays red (cmux#39287, run 46210538087).
        self.assertIn('"${GITHUB_EVENT_NAME:-}" == pull_request', types.run)
        self.assertIn("fast_gate_webviews_checks.py --repo .. --base", types.run)
        self.assertIn("--only typecheck", types.run)
        self.assertIn("scripts/ci/fast_gate_webviews_checks.py", types.inputs)
        # The real-push fixture suite exhausted 360 s alongside the routed checks (run 46167738798).
        # Keep it out of their shared pool, as the other integration suites already are.
        self.assertTrue(hooks.alone)
        self.assertFalse(types.alone)
        # The typecheck's bound fits two whole-tree passes (the merge, then the base worktree when the merge is red)
        # under load: at 360 s that second pass ran out with no verdict and the rerun went green (jobs 141123081239,
        # 141217465638, 141297814681).
        for step, bound in ((hooks, 360), (types, 900)):
            self.assertTrue(step.blocks)
            self.assertEqual((step.job, step.tier, step.timeout), ("linux", "push", bound))
            self.assertEqual(step.needs, ("bun", "node"))
        # The hook tests run on throwaway repositories and read only the hook's own files of the real tree, so a
        # webviews source change routes the typecheck alone (Leo, 2026-11-23: "de facto, im asking for 99% fewer
        # minutes of ci time, period."); the post-merge batch still runs every linux step.
        self.assertNotIn("webviews/**", hooks.inputs)
        self.assertEqual(hooks.nightly, types.nightly)
        self.assertIn(types.name, ci_steps.route(table, ["webviews/src/App.tsx"])["linux"])
        self.assertNotIn(hooks.name, ci_steps.route(table, ["webviews/src/App.tsx"]).get("linux", []))
        for path in ("scripts/web_lint_prepush.py", "tests/test_web_lint_prepush.py",
                     ".github/workflows/cmux-next-web-lint.yml"):
            with self.subTest(path=path):
                for name in (hooks.name, types.name):
                    self.assertIn(name, ci_steps.route(table, [path])["linux"])
                    self.assertIn(name, self.landing([path])[2][1])
        for path in ("webviews/package.json", "scripts/web-lint.sh"):
            with self.subTest(path=path):
                self.assertIn(hooks.name, ci_steps.route(table, [path])["linux"])

    def test_a_landing_head_off_the_nightly_steps_starts_nothing(self) -> None:
        start, _, (jobs, only) = self.landing(["docs/x.md"])
        self.assertNotIn("pr-pipeline.yml", start)
        self.assertEqual((jobs, only), ([], []))
        # A web/ page reaches the four web test shards, tier 2 again since #67105 (RFD 0200 rollback rule), and only them.
        start, _, (jobs, only) = self.landing(["web/app/page.css"])
        self.assertIn("pr-pipeline.yml", start)
        self.assertEqual((jobs, only), (["linux"], ["web-tests-1", "web-tests-2", "web-tests-3", "web-tests-4"]))

    def test_a_full_tier_head_runs_its_whole_route(self) -> None:
        start, _, (jobs, only) = self.landing(["cmux-tui/Cargo.lock"], decided=("full", "ready-to-land"))
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("linux", jobs)
        self.assertEqual(only, [], "the linux job runs every routed step; the nightly steps keep every input there")

    def test_a_cheap_head_not_landing_still_waits(self) -> None:
        start, _, (_, only) = self.landing(["cmux-tui/Cargo.lock"], decided=("cheap", "ready head before ready-to-land"))
        self.assertNotIn("pr-pipeline.yml", start)
        self.assertEqual(only, [])

    def test_the_switch_off_starts_nothing(self) -> None:
        with mock.patch.dict(os.environ, {"CI_NIGHTLY_GATE_ON_LAND": "0"}):
            start, _, (jobs, only) = self.landing(["first-party-apps/notes/src/app.ts"])
        self.assertNotIn("pr-pipeline.yml", start)
        self.assertEqual(only, [])

    def test_phone_speed_runs_on_each_affected_landing_input(self) -> None:
        for path in ("cmux-tui/crates/cmux-terminal-projection/src/lib.rs",
                     "scripts/bench/phone-speed/src/main.rs", "cmux-tui/Cargo.lock"):
            with self.subTest(path=path):
                start, why, (jobs, only) = self.landing([path])
                self.assertIn("pr-pipeline.yml", start)
                self.assertIn("phone speed gate", why["pr-pipeline.yml"])
                self.assertEqual(jobs, ["linux"])
                # A crate's Rust source also reaches the persisted-formats registry, next-state-roots and
                # next-crash-safety (land_gate steps on every cmux-tui/crates/*/src .rs). The idle daemon tests read
                # Cargo.lock but are tier B: post-merge. The .rs also reaches the privacy and egress registries
                # (egress-scan-guards) and the spawn-owner ratchet (next-spawn-owner-ratchet, #64665), both land_gate.
                # python-tests-reading-changes (inputs_from ci/test-reads.txt) joins when a Python test reads the file,
                # shell-guards-reading-changes (inputs_from ci/shell-guard-reads.txt, #70777) when a shell guard does.
                expected = {"cmux-tui/crates/cmux-terminal-projection/src/lib.rs":
                                ["egress-scan-guards", "persisted-formats",
                                 "next-state-roots", "next-spawn-owner-ratchet", "next-crash-safety", "android-parity",
                                 "ios-link-echo-budget", "phone-speed-icount"],
                            "cmux-tui/Cargo.lock": ["rust-notices", "acpmux-client-unit", "android-parity", "cmux-computer-use-lib", "cmux-next-tui-apps", "cmux-next-tui-extracted-crates", "cmux-rd-link-net", "cmux-view-rows-unit", "computer-use-macos-check", "ios-link-echo-budget", "python-tests-reading-changes-1", "python-tests-reading-changes-2", "python-tests-reading-changes-3", "python-tests-reading-changes-4",
                                                    "session-move-tests", "shell-guards-reading-changes", "phone-speed-icount"]
                            }.get(path, [*self.reading_parts([path]), "phone-speed-icount"])
                self.assertEqual(only, expected)

    def test_phone_speed_does_not_depend_on_the_nightly_mirror_switch(self) -> None:
        with mock.patch.dict(os.environ, {"CI_NIGHTLY_GATE_ON_LAND": "0", "CI_IOS_FAST_VERDICT": "0"}):
            start, _, (jobs, only) = self.landing(["cmux-tui/crates/cmux-terminal-projection/src/lib.rs"])
        self.assertIn("pr-pipeline.yml", start)
        self.assertEqual((jobs, only), (["linux"], ["phone-speed-icount"]))

    def test_phone_speed_keeps_the_full_tier_and_cheap_nonlanding_routes(self) -> None:
        path = "scripts/bench/phone-speed/src/main.rs"
        start, _, (jobs, only) = self.landing([path], decided=("full", "ready-to-land"))
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("linux", jobs)
        self.assertEqual(only, [])
        start, _, (jobs, only) = self.landing([path], decided=("cheap", "ready head before ready-to-land"))
        self.assertNotIn("pr-pipeline.yml", start)
        self.assertEqual((jobs, only), ([], []))

    def test_phone_speed_unknown_paths_run_but_unrelated_paths_do_not(self) -> None:
        start, _, (jobs, only) = self.landing(None)
        self.assertIn("pr-pipeline.yml", start)
        self.assertIn("linux", jobs)
        self.assertIn("phone-speed-icount", only)
        start, _, (jobs, only) = self.landing(["docs/x.md"])
        self.assertNotIn("pr-pipeline.yml", start)
        self.assertEqual((jobs, only), ([], []))

    def test_the_workflows_pass_only_through(self) -> None:
        router = _safe_load_yaml((ROOT / ".github/workflows/pr-router.yml").read_text())["jobs"]
        pipeline = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        self.assertEqual(router["route"]["outputs"]["only"], "${{ steps.route.outputs.only }}")
        self.assertEqual(router["pipeline"]["with"]["only"], "${{ needs.route.outputs.only || \'\' }}")
        self.assertIn("only", pipeline[True]["workflow_call"]["inputs"] if True in pipeline else
                      pipeline["on"]["workflow_call"]["inputs"])
        run = next(s for s in pipeline["jobs"]["linux"]["steps"] if s.get("id") == "run")
        self.assertEqual(run["env"]["ROUTER_ONLY"], "${{ inputs.only }}")
        self.assertIn('--only "$ROUTER_ONLY"', run["run"])


def table(steps: str, jobs: str = 'linux = "l"\nadvisory = "a"') -> ci_steps.Table:
    import tomllib

    return ci_steps.parse(tomllib.loads(f"[jobs]\n{jobs}\n{textwrap.dedent(steps)}"))



# pr-pipeline.yml's heavy linux jobs run at the land tier (Leo, 2026-11-23: "de facto, im asking for 99% fewer minutes
# of ci time, period."): tests/test_head_tier.py land_tier_condition and the label guard of
# tests/test_ci_label_events_skip_full_ci.py, exactly as #54886 put them on every gated workflow. The router (a
# workflow_call caller) passes its pull_request event through, so the same expression reads the same head.
PIPELINE_LAND_TIER_JOBS = ("linux", "web-browser", "ios", "mac")
PIPELINE_LAND_TIER = "(github.event_name != 'pull_request' || (contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0')) || (github.event.pull_request.draft == true && (vars.CI_DRAFT_CHEAP_TIER || '1') == '0') || (github.event.pull_request.draft != true && (contains(github.event.pull_request.labels.*.name, 'ready-to-land') || github.event.pull_request.base.ref != 'feat-cmux-next' || github.event.pull_request.head.repo.full_name != github.repository || (vars.CI_LAND_TIER || '1') == '0')))"
PIPELINE_LABEL_GUARD = '!(github.event_name == \'pull_request\' && github.event.pull_request.base.ref == \'feat-cmux-next\' && (github.event.action == \'labeled\' || github.event.action == \'unlabeled\') && !contains(fromJSON(\'["full-ci","ready-to-land"]\'), github.event.label.name))'
# cmux#72470: a pull request never builds the iPhone app. The ios job and its macOS leg
# ios-macos lead with this, so a push or a dispatch alone reaches the rest of their condition.
PIPELINE_NO_PULL_REQUEST = "github.event_name != 'pull_request'"
# #76204: the overflow switch (vars.CI_OVERFLOW_LINUX) reaches web-browser, whose environment holds no secret, on every
# event. linux reads it on a pull request only: its pull request run holds no secret (the base-red decide reads with
# github.token; #79871: a secret-holding job never reads overflow), and its push run keeps the owned label and its
# ci-routing-agent environment. A fork pull request and a fork's own run stay on GitHub's runners.
PIPELINE_RUNS_ON_FORKS = ("${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || github.event_name == "
                          "'pull_request' && github.event.pull_request.head.repo.full_name != github.repository && "
                          "'ubuntu-24.04' || ")
PIPELINE_LINUX_RUNS_ON = (PIPELINE_RUNS_ON_FORKS + "github.event_name == 'pull_request' && vars.CI_OVERFLOW_LINUX && "
                          "vars.CI_OVERFLOW_LINUX_L || github.event_name == 'pull_request' && vars.CI_OVERFLOW_LINUX || "
                          "'cmux-linux' }}")
# Both measure over the 4x8 overflow shape under pr-router.yml (11.3 and 15.0 GiB): the L label first (overflow_memory_floor.py).
PIPELINE_WEB_BROWSER_RUNS_ON = (PIPELINE_RUNS_ON_FORKS
                                + "vars.CI_OVERFLOW_LINUX && vars.CI_OVERFLOW_LINUX_L || vars.CI_OVERFLOW_LINUX || 'cmux-linux' }}")
PIPELINE_NEVER_ON_A_PULL_REQUEST = ("ios", "ios-macos")
# The kit gate (cmux-infra pr_router.py kit_gate, tests/test_ci_pr_kit_route.py): a same-repo landing pull request
# whose change routes ios-kit runs those two jobs anyway (cmux#72470 had taken every pull request off them).
PIPELINE_KIT_ON_A_PULL_REQUEST = ("(github.event_name == 'pull_request' && inputs.kit && "
                                  "github.event.pull_request.head.repo.full_name == github.repository)")
# The linux job's heavy-at-land switch (CI_PR_LINUX_AT_LAND=1): a ready-to-land head runs it only on the event that
# adds the label. Unset, the expression reads as PIPELINE_LAND_TIER.
PIPELINE_LINUX_LAND_TIER = PIPELINE_LAND_TIER.replace(
    "contains(github.event.pull_request.labels.*.name, 'ready-to-land') ||",
    "(contains(github.event.pull_request.labels.*.name, 'ready-to-land') && ((format('{0}', vars.CI_PR_LINUX_AT_LAND) != '1' && format('{0}', vars.CI_PR_FULL_AT_LAND) != '1') || (github.event.action == 'labeled' && github.event.label.name == 'ready-to-land'))) || inputs.only != '' ||", 1)
# CI_PR_FULL_AT_LAND=1 gives the rest of the heavy set (web-browser, ios, mac) the same one-shot rule.
# Unset, it reads as PIPELINE_LAND_TIER.
PIPELINE_HEAVY_LAND_TIER = PIPELINE_LAND_TIER.replace(
    "contains(github.event.pull_request.labels.*.name, 'ready-to-land') ||",
    "(contains(github.event.pull_request.labels.*.name, 'ready-to-land') && (format('{0}', vars.CI_PR_FULL_AT_LAND) != '1' || (github.event.action == 'labeled' && github.event.label.name == 'ready-to-land'))) ||", 1)

class TableRulesTest(unittest.TestCase):
    def test_the_repository_table_loads(self) -> None:
        t = ci_steps.load()
        self.assertLessEqual(len(t.jobs), ci_steps.MAX_JOBS)
        self.assertIn("advisory", t.jobs)
        for step in t.steps.values():
            if not step.blocks:
                self.assertEqual((step.job, step.klass), ("advisory", "idle"), step.name)

    def test_at_most_eight_jobs(self) -> None:
        jobs = "\n".join(f'j{i} = "x"' for i in range(9))
        with self.assertRaisesRegex(ci_steps.TableError, "at most 8"):
            table("", jobs)

    def test_an_advisory_step_runs_idle_in_the_advisory_job(self) -> None:
        with self.assertRaisesRegex(ci_steps.TableError, "does not block"):
            table('[step.a]\njob = "linux"\nblocks = false\nclass = "idle"\nrun = "true"')
        with self.assertRaisesRegex(ci_steps.TableError, "does not block"):
            table('[step.a]\njob = "advisory"\nblocks = false\nrun = "true"')
        with self.assertRaisesRegex(ci_steps.TableError, "holds only"):
            table('[step.a]\njob = "advisory"\nrun = "true"')

    def test_unknown_job_or_key(self) -> None:
        with self.assertRaisesRegex(ci_steps.TableError, "not one of"):
            table('[step.a]\njob = "mac"\nrun = "true"')
        with self.assertRaisesRegex(ci_steps.TableError, "unknown keys"):
            table('[step.a]\njob = "linux"\nrun = "true"\nblock = false')

    def test_route_by_inputs_and_label(self) -> None:
        t = table('''
            [step.web]
            job = "linux"
            inputs = ["webviews/**"]
            run = "true"
            [step.rust]
            job = "linux"
            inputs = ["cmux-tui/**/*.rs"]
            run = "true"
            [step.perf]
            job = "advisory"
            blocks = false
            class = "idle"
            labels = ["perf"]
            run = "true"
        ''')
        self.assertEqual(ci_steps.route(t, ["webviews/src/a.tsx"]), {"linux": ["web"], "advisory": ["perf"]})
        self.assertEqual(ci_steps.route(t, ["cmux-tui/src/main.rs"])["linux"], ["rust"])
        self.assertEqual(ci_steps.route(t, ["docs/x.md"]), {"advisory": ["perf"]})
        self.assertEqual(ci_steps.route(t, None)["linux"], ["web", "rust"], "an unknown diff routes every step")
        self.assertEqual(ci_steps.route(t, None, "perf"), {"advisory": ["perf"]})
        self.assertEqual(ci_steps.route(t, None, "risk:low"), {})

    def test_ignore_drops_paths_from_inputs(self) -> None:
        t = table('''
            [step.kit]
            job = "linux"
            inputs = ["cmux-next-ios/**"]
            ignore = ["cmux-next-ios/verify/**", "**/*.md", "!cmux-next-ios/**/Resources/**"]
            run = "true"
        ''')
        self.assertEqual(t.steps["kit"].ignore, ("cmux-next-ios/verify/**", "**/*.md", "!cmux-next-ios/**/Resources/**"))
        self.assertTrue(ci_steps.routed(t.steps["kit"], ["cmux-next-ios/Kit/Resources/notes.md"]), "the last match decides")
        self.assertTrue(ci_steps.routed(t.steps["kit"], ["cmux-next-ios/Sources/A.swift"]))
        self.assertFalse(ci_steps.routed(t.steps["kit"], ["cmux-next-ios/README.md"]))
        self.assertFalse(ci_steps.routed(t.steps["kit"], ["cmux-next-ios/verify/x.swift"]))
        self.assertTrue(ci_steps.routed(t.steps["kit"], ["cmux-next-ios/README.md", "cmux-next-ios/A.swift"]))
        self.assertTrue(ci_steps.routed(t.steps["kit"], None))
        for bad in ('inputs = ["a/**"]\nignore = ["/a"]', 'inputs = ["a/**"]\nignore = ["!a"]', 'ignore = ["a"]'):
            with self.subTest(bad=bad), self.assertRaisesRegex(ci_steps.TableError, "ignore"):
                table(f'[step.a]\njob = "linux"\n{bad}\nrun = "true"')


class RunnerTest(unittest.TestCase):
    def run_job(self, t: ci_steps.Table, job: str, label: str | None = None,
                only: list[str] | None = None) -> tuple[int, str]:
        out = io.StringIO()
        env = {k: v for k, v in os.environ.items() if k != "GITHUB_STEP_SUMMARY"}
        old = os.environ
        os.environ = env  # the summary goes nowhere
        try:
            code = ci_steps.run_job(t, job, None, label, out, only=only)
        finally:
            os.environ = old
        return code, out.getvalue()

    def test_an_advisory_failure_or_timeout_never_blocks(self) -> None:
        t = table('''
            [step.fails]
            job = "advisory"
            blocks = false
            class = "idle"
            title = "Fails"
            run = "echo before; exit 3"
            [step.hangs]
            job = "advisory"
            blocks = false
            class = "idle"
            timeout = 1
            run = "sleep 30"
            [step.passes]
            job = "advisory"
            blocks = false
            class = "idle"
            run = "echo fine"
        ''')
        code, out = self.run_job(t, "advisory")
        self.assertEqual(code, 0, out)
        self.assertIn("::warning title=Fails::step fails exited 3 (advisory: never blocks)", out)
        self.assertIn("step hangs ran past its 1 s (advisory: never blocks)", out)
        self.assertIn("before", out)
        self.assertIn("fine", out)
        self.assertNotIn("::error", out)

    def test_a_timed_out_step_whose_group_cannot_be_signalled_still_times_out(self) -> None:
        # macOS answers killpg with EPERM, not ESRCH, when each process left in the step's group is a zombie
        # (tests/test_ci_killpg_tolerates_eperm.py). The step ran past its timeout all the same: no exception,
        # code None, and what the step printed is read.
        step = table('[step.slow]\njob = "linux"\ntimeout = 1\nrun = "echo before; sleep 2"').steps["slow"]
        with mock.patch.object(ci_steps.os, "killpg", side_effect=PermissionError(1, "Operation not permitted")):
            result = ci_steps.run_step(step)
        self.assertIsNone(result.code)
        self.assertIn("before", result.output)

    def test_a_blocking_failure_fails_the_job(self) -> None:
        t = table('[step.a]\njob = "linux"\nrun = "false"\n[step.b]\njob = "linux"\nrun = "true"')
        code, out = self.run_job(t, "linux")
        self.assertEqual(code, 1)
        self.assertIn("::error title=a::step a exited 1", out)

    def test_bash_runs_strict(self) -> None:
        t = table('[step.a]\njob = "linux"\nrun = "false | true\\necho reached"')
        code, out = self.run_job(t, "linux")
        self.assertEqual(code, 1, "pipefail: a failed stage fails the step")
        self.assertNotIn("reached", out)

    def test_steps_run_at_once(self) -> None:
        steps = "".join(f'[step.s{i}]\njob = "linux"\nrun = "sleep 1"\n' for i in range(4))
        t = table(steps)
        start = __import__("time").monotonic()
        code, _ = self.run_job(t, "linux")
        self.assertEqual(code, 0)
        self.assertLess(__import__("time").monotonic() - start, 3.5)

    def test_a_label_event_runs_only_its_steps(self) -> None:
        t = table('''
            [step.perf]
            job = "advisory"
            blocks = false
            class = "idle"
            labels = ["perf"]
            run = "echo perf-ran"
            [step.other]
            job = "advisory"
            blocks = false
            class = "idle"
            run = "echo other-ran"
        ''')
        _, out = self.run_job(t, "advisory", "perf")
        self.assertIn("perf-ran", out)
        self.assertNotIn("other-ran", out)
        _, out = self.run_job(t, "advisory", "media-tour")
        self.assertIn("No step of job advisory", out)

    ONLY = '''
        [step.one]
        job = "advisory"
        blocks = false
        class = "idle"
        run = "echo one-ran"
        [step.two]
        job = "advisory"
        blocks = false
        class = "idle"
        run = "echo two-ran"
        [step.three]
        job = "advisory"
        blocks = false
        class = "idle"
        run = "echo three-ran named=${CI_STEP_NAMED:-}."
    '''

    def test_only_runs_the_named_subset(self) -> None:
        t = table(self.ONLY)
        self.assertEqual(ci_steps.parse_only("one, three"), ["one", "three"])
        self.assertEqual(ci_steps.parse_only("one three\n"), ["one", "three"])
        code, out = self.run_job(t, "advisory", only=ci_steps.parse_only("one,three"))
        self.assertEqual(code, 0, out)
        self.assertIn("one-ran", out)
        self.assertIn("three-ran", out)
        self.assertNotIn("two-ran", out)

    def test_only_skips_a_name_the_table_lacks(self) -> None:
        # The pull request that adds a step runs against a base whose table lacks it: a notice, never an error.
        t = table(self.ONLY)
        code, out = self.run_job(t, "advisory", only=["two", "added-later"])
        self.assertEqual(code, 0, out)
        self.assertIn("::notice title=Step table::no step added-later", out)
        self.assertIn("two-ran", out)
        self.assertNotIn("one-ran", out)
        code, out = self.run_job(t, "advisory", only=["added-later"])
        self.assertEqual(code, 0, out)
        self.assertIn("No step of job advisory", out)

    def test_empty_only_runs_every_routed_step(self) -> None:
        t = table(self.ONLY)
        self.assertEqual(ci_steps.parse_only(""), [])
        for only in (None, [], ci_steps.parse_only(" , ")):
            with self.subTest(only=only):
                _, out = self.run_job(t, "advisory", only=only)
                for name in ("one", "two", "three"):
                    self.assertIn(f"{name}-ran", out)

    def test_only_on_the_command_line(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp, "steps.toml")
            path.write_text('[jobs]\nadvisory = "a"\n' + textwrap.dedent(self.ONLY))
            env = {k: v for k, v in os.environ.items() if k != "GITHUB_STEP_SUMMARY"}
            # A routed run names no step, even when a step run by name (CI_STEP_NAMED) starts it.
            env["CI_STEP_NAMED"] = "three"
            run = subprocess.run(
                [sys.executable, str(ROOT / "scripts/ci/ci_steps.py"), "--table", str(path), "run", "--job", "advisory",
                 "--only", "three gone"], env=env, capture_output=True, text=True, timeout=60,
            )
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("three-ran named=.", run.stdout)
            self.assertNotIn("one-ran", run.stdout)
            self.assertIn("no step gone", run.stdout)


PR_CHECKS_STEPS = ("pr-size", "ui-review", "split-plan", "swift-logic", "review-link")



class NamedStepTest(unittest.TestCase):
    """`ci/run step NAME` (the build fleet's `cmux-ci run --step NAME`): one step by name, whatever routes it, with the
    step's own verdict. Leo, 2026-11-19: "can't you... just be able to run whatever ci steps?"."""

    TABLE = textwrap.dedent('''
        [step.lint]
        job = "linux"
        inputs = ["never/matched/**"]
        run = "echo lint-ran named=${CI_STEP_NAMED:-}."
        [step.other]
        job = "linux"
        run = "echo other-ran"
        [step.warns]
        job = "advisory"
        blocks = false
        class = "idle"
        run = "echo warns-ran; exit 3"
        [step.labelled]
        job = "advisory"
        blocks = false
        class = "idle"
        labels = ["perf"]
        run = "echo labelled-ran"
        [step.swift]
        job = "mac"
        run = "echo swift-ran"
    ''')

    def step(self, name: str, system: str = "Linux") -> tuple[int, str]:
        t = table(self.TABLE, jobs='linux = "l"\nadvisory = "a"\nmac = "m"')
        out = io.StringIO()
        env = {k: v for k, v in os.environ.items() if k not in ("GITHUB_STEP_SUMMARY", "CI_STEP_NAMED")}
        old = os.environ
        os.environ = env
        try:
            code = ci_steps.run_named_step(t, name, out, system=system)
            self.assertNotIn("CI_STEP_NAMED", os.environ, "the step's name stays with the step")
        finally:
            os.environ = old
        return code, out.getvalue()

    def test_it_runs_only_that_step_whatever_its_inputs(self) -> None:
        code, out = self.step("lint")
        self.assertEqual(code, 0, out)
        # The step sees its own name (CI_STEP_NAMED: a step that runs only by name, lifecycle-accounts-walk, reads it).
        self.assertIn("lint-ran named=lint.", out)
        self.assertNotIn("other-ran", out)

    def test_a_non_blocking_step_that_fails_fails_the_run(self) -> None:
        code, out = self.step("warns")
        self.assertEqual(code, 1, out)
        self.assertIn("warns-ran", out)

    def test_a_labelled_step_runs_as_its_label_event(self) -> None:
        code, out = self.step("labelled")
        self.assertEqual(code, 0, out)
        self.assertIn("labelled-ran", out)

    def test_an_unknown_step_is_refused_not_passed(self) -> None:
        code, out = self.step("added-later")
        self.assertEqual(code, 2, out)
        self.assertIn("no step 'added-later'", out)

    def test_a_step_of_another_os_is_refused(self) -> None:
        code, out = self.step("swift", system="Linux")
        self.assertEqual(code, 2, out)
        self.assertIn("runs on Darwin", out)
        self.assertNotIn("swift-ran", out)
        code, out = self.step("swift", system="Darwin")
        self.assertEqual(code, 0, out)
        self.assertIn("swift-ran", out)
        code, _ = self.step("lint", system="Darwin")
        self.assertEqual(code, 2)

    def test_a_timed_out_step_whose_output_a_stray_session_holds_still_ends(self) -> None:
        # A process the step put in its own session is outside the killed group and keeps the output pipe open:
        # the read after the kill ends at DRAIN_TIMEOUT with what was printed (batch 46231028589's linux job hung 3 h+).
        with tempfile.TemporaryDirectory() as d:
            pid_file = Path(d) / "pid"
            run = f"echo before; setsid bash -c 'echo $$ > {pid_file}; exec sleep 60' & sleep 5"
            step = table(f"[step.stray]\njob = \"linux\"\ntimeout = 1\nrun = {json.dumps(run)}").steps["stray"]
            try:
                with mock.patch.object(ci_steps, "DRAIN_TIMEOUT", 1):
                    began = time.monotonic()
                    result = ci_steps.run_step(step)
                self.assertLess(time.monotonic() - began, 20)
                self.assertIsNone(result.code)
                self.assertIn("before", result.output)
                self.assertIn("still holds it", result.output)
            finally:
                if pid_file.exists():
                    try:
                        os.kill(int(pid_file.read_text().strip()), signal.SIGKILL)
                    except (ProcessLookupError, ValueError):
                        pass

    def test_the_fleet_entry_runs_ci_run_step(self) -> None:
        script = (ROOT / "scripts" / "ci" / "run-step.sh").read_text()
        self.assertIn('exec python3 ci/run step "$step"', script)
        self.assertIn("^[a-z0-9][a-z0-9-]*$", script)


class FakeStore:
    """The controller's step-result store, in memory."""

    def __init__(self, write: bool = True) -> None:
        self.passes: dict[str, dict] = {}
        self.posts: list[tuple[str, str, str, bool]] = []
        self.lookups: list[tuple[str, str, bool]] = []
        self.write = write
        self.error = ""

    def lookup(self, key: str, step: str, audit: bool = False) -> dict | None:
        self.lookups.append((key, step, audit))
        return self.passes.get(key)

    def post(self, key: str, step: str, outcome: str, seconds: float, audit: bool = False) -> None:
        if not self.write:
            return
        self.posts.append((key, step, outcome, audit))
        if outcome == "pass":
            self.passes[key] = {"key": key, "step": step, "run_url": "https://example/run/1", "at": "t", "runner": "r"}
        else:
            self.passes.pop(key, None)


@contextlib.contextmanager
def dropping_listener():
    """A local port that reads each request line, notes its method and closes the connection unanswered."""
    import socket
    import threading

    methods: list[str] = []
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    sock.listen(16)
    sock.settimeout(0.2)
    done = threading.Event()

    def serve() -> None:
        while not done.is_set():
            try:
                conn, _addr = sock.accept()
            except (TimeoutError, socket.timeout):
                continue
            except OSError:
                return
            with conn:
                conn.settimeout(2)
                try:
                    line = conn.makefile("rb").readline()
                except OSError:
                    line = b""
                if line:
                    methods.append(line.split(b" ", 1)[0].decode("ascii", "replace"))

    thread = threading.Thread(target=serve, daemon=True)
    thread.start()
    try:
        yield sock.getsockname()[1], methods
    finally:
        done.set()
        thread.join(5)
        sock.close()


class StepResultsTest(unittest.TestCase):
    """Step results by input hash: a step whose inputs passed before is reused, not run again."""

    _TEMPLATE: Path | None = None

    @classmethod
    def _ensure_template(cls) -> Path:
        if cls._TEMPLATE is not None and cls._TEMPLATE.exists():
            return cls._TEMPLATE
        tmpl = Path(tempfile.mkdtemp(prefix="step-results-tmpl-"))
        owner_pid = os.getpid()
        atexit.register(lambda d=str(tmpl), p=owner_pid: shutil.rmtree(d, ignore_errors=True) if os.getpid() == p else None)
        subprocess.run(["git", "init", "-q", str(tmpl)], check=True)
        (tmpl / "a").mkdir()
        (tmpl / "a" / "x.txt").write_text("one\n")
        (tmpl / "b.txt").write_text("other\n")
        git = ["git", "-C", str(tmpl), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "c"], check=True)
        cls._TEMPLATE = tmpl
        return tmpl

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name) / "repo"
        shutil.copytree(self._ensure_template(), self.root)
        self.marker = Path(self.tmp.name) / f"{self.root.name}-ran"
        self.table = table(f'''
            [setup]
            linux = "echo setup >> {self.marker}"
            [step.a]
            job = "linux"
            inputs = ["a/**"]
            run = "echo a >> {self.marker}"
            [step.event]
            job = "linux"
            inputs = ["a/**"]
            run = "echo ${{HEAD_SHA:-event}} >> {self.marker}"
        ''')

    def tearDown(self) -> None:
        self.marker.unlink(missing_ok=True)
        self.tmp.cleanup()

    def commit(self) -> None:
        git = ["git", "-C", str(self.root), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "--allow-empty", "-m", "c"], check=True)

    def run_job(self, store, paths=None, env_extra=None) -> tuple[int, str, list[str]]:
        self.marker.unlink(missing_ok=True)
        out = io.StringIO()
        env = self.job_env()
        env.update(env_extra or {})
        old = os.environ
        os.environ = env
        try:
            code = ci_steps.run_job(self.table, "linux", paths, None, out, store=store, root=self.root)
        finally:
            os.environ = old
        ran = self.marker.read_text().split() if self.marker.exists() else []
        return code, out.getvalue(), ran

    @staticmethod
    def job_env() -> dict[str, str]:
        return {k: v for k, v in os.environ.items() if k != "GITHUB_STEP_SUMMARY"}

    def key(self, name: str, paths=None) -> str:
        # The env run_job keys with: on a runner MACHINE_VARS (RUNNER_OS, ...) are set, and an empty env made another key.
        files = ci_steps.tracked_files(self.root)
        return ci_steps.step_key(self.table.steps[name], self.table, files, ci_steps.head_tree(self.root), paths,
                                 self.job_env())

    def test_reusable_excludes_event_readers_advisory_labels_and_opt_out(self) -> None:
        t = table('''
            [step.plain]
            job = "linux"
            run = "python3 tests/x.py"
            [step.reads]
            job = "linux"
            run = "echo ${PR}"
            [step.off]
            job = "linux"
            reuse = false
            run = "true"
            [step.labeled]
            job = "linux"
            labels = ["perf"]
            run = "true"
            [step.adv]
            job = "advisory"
            blocks = false
            class = "idle"
            run = "true"
        ''')
        self.assertEqual([n for n, s in t.steps.items() if ci_steps.reusable(s)], ["plain"])

    def test_the_key_follows_input_contents_only(self) -> None:
        before = self.key("a")
        (self.root / "b.txt").write_text("changed outside the inputs\n")
        self.commit()
        self.assertEqual(self.key("a"), before, "a path outside the inputs leaves the key")
        (self.root / "a" / "x.txt").write_text("two\n")
        self.commit()
        self.assertNotEqual(self.key("a"), before, "an input's content moves the key")
        self.assertNotEqual(self.key("a", ["a/x.txt"]), self.key("a", ["a/y.txt"]),
                            "the changed inputs are part of the key (a step's own router reads them)")
        self.assertEqual(self.key("a", ["a/x.txt", "b.txt"]), self.key("a", ["a/x.txt"]))

    def test_a_refusing_store_is_named_in_the_log_and_a_plain_miss_is_not(self) -> None:
        # 2026-11-25: the pool runners' calls were refused and every one read as a miss, so the store stayed empty
        # with nothing in any log saying why.
        import http.server
        import threading

        class Handler(http.server.BaseHTTPRequestHandler):
            status = 401

            def do_GET(self) -> None:
                self.send_response(Handler.status)
                self.end_headers()
                self.wfile.write(b'{"miss":true}' if Handler.status == 404 else b"tagged node carries no client tag")

            do_POST = do_GET

            def log_message(self, *args) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        # The log line names the phase and the status. Its wording is the transport's: urlopen's HTTPError reads
        # "lookup HTTP 401: <reason>", the keep-alive pool (cmux-infra#10277) "lookup failed: HTTP 401".
        refused = r"{} (?:failed: )?HTTP {}"
        store = ci_steps.StepResults(f"http://127.0.0.1:{server.server_port}", True, {})
        code, out, _ran = self.run_job(store)
        self.assertEqual(code, 0, out)
        self.assertRegex(out, refused.format("lookup", 401))
        self.assertIn("nothing reused or stored", out)
        Handler.status = 404
        store = ci_steps.StepResults(f"http://127.0.0.1:{server.server_port}", True, {})
        code, out, _ran = self.run_job(store)
        self.assertEqual(code, 0, out)
        self.assertRegex(out, refused.format("write", 404), "a 404 lookup is a miss; the refused write still shows")
        self.assertNotRegex(out, refused.format("lookup", r"\d"))
        server.shutdown()
        server.server_close()
        # An unreachable store: every connection is dropped once its request line is read. The calls are counted
        # where they arrive, not by patching a client function, so the count holds whichever transport ci_steps
        # uses (it moved from urlopen to a keep-alive pool in cmux-infra#10277 and this test stopped seeing calls).
        with dropping_listener() as (port, methods):
            store = ci_steps.StepResults(f"http://127.0.0.1:{port}", True, {})
            code, out, _ran = self.run_job(store)
        self.assertEqual(code, 0, out)
        self.assertEqual(methods.count("GET"), ci_steps.RETRY_CALLS,
                         "an unreachable store is asked once more, then left alone for lookups")
        self.assertLessEqual(methods.count("POST"), ci_steps.RETRY_CALLS, "writes try again on their own, once")
        self.assertIn("lookup failed", out)

    def test_a_lookup_that_timed_out_still_stores_the_passes(self) -> None:
        # 2026-12-01 01:30Z: post-merge batch 46553659118's six linux legs each ended "step-results lookup failed:
        # The read operation timed out; nothing reused or stored". The one timed-out lookup left the store down
        # for the job's writes too, so 98 minutes of passes were never stored and the next batch reused 0 again.
        import http.server
        import threading

        seen = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                seen.append("GET")
                self.send_response(530)
                self.end_headers()

            def do_POST(self) -> None:
                seen.append("POST")
                self.send_response(200)
                self.end_headers()
                self.wfile.write(b"{}")

            def log_message(self, *args) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            store = ci_steps.StepResults(f"http://127.0.0.1:{server.server_port}", True, {})
            real = ci_steps.urllib.request.urlopen
            first = []

            def flaky(req, *args, **kwargs):
                if getattr(req, "get_method", lambda: "GET")() == "GET" and not first:
                    first.append(1)
                    raise TimeoutError("The read operation timed out")
                return real(req, *args, **kwargs)
            with mock.patch.object(ci_steps.urllib.request, "urlopen", flaky):
                code, out, _ran = self.run_job(store)
        finally:
            server.shutdown()
            server.server_close()
        self.assertEqual(code, 0, out)
        self.assertIn("POST", seen, "the passes are written though a lookup timed out")
        self.assertGreater(store.stored, 0)
        self.assertIn("stored anyway", out)
        self.assertNotIn("nothing reused or stored", out)

    def test_a_gateway_5xx_is_asked_once_more(self) -> None:
        # A real server answers, so the retry is seen whichever transport ci_steps uses: patching urlopen stopped
        # reaching the store when cmux-infra#10277 moved its calls to a keep-alive pool.
        import http.server
        import threading

        answers = [530, 404]
        asked = []

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                asked.append(self.command)
                self.send_response(answers.pop(0) if answers else 500)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *args) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            store = ci_steps.StepResults(f"http://127.0.0.1:{server.server_port}", True, {})
            self.assertIsNone(store.lookup("0" * 64, "a"))
        finally:
            server.shutdown()
            server.server_close()
        self.assertEqual(answers, [], "the 530 was asked again")
        self.assertEqual(asked, ["GET", "GET"])
        self.assertEqual(store.error, "", "a 404 after a retried 530 is a plain miss")

    def test_a_pass_is_stored_then_reused_and_the_setup_skipped(self) -> None:
        store = FakeStore()
        code, out, ran = self.run_job(store)
        self.assertEqual(code, 0, out)
        self.assertIn("a", ran)
        self.assertIn("setup", ran)
        self.assertEqual([(s, o) for _k, s, o, _a in store.posts], [("a", "pass")], "only the reusable step posts")
        with mock.patch.object(ci_steps, "audited", return_value=False):
            code, out, ran = self.run_job(store)
        self.assertEqual(code, 0, out)
        self.assertNotIn("a", ran, "the reused step did not run")
        self.assertIn("setup", ran, "the event step still runs, so the setup does")
        self.assertIn("Reused: this step's inputs", out)
        summary = ci_steps.report([ci_steps.Result(self.table.steps["a"], 0, 0.0, "", reused="u")], "linux",
                                  io.StringIO(), logs=False)
        self.assertIn("| a | yes | pr | reused |", summary)
        self.assertIn("1 of 2 routed steps reused", out)

    def test_a_skipped_alone_step_stores_no_pass(self) -> None:
        # A skipped step never ran: storing a pass under its key would let a later run reuse a verdict nobody had.
        self.table.steps.pop("event")
        self.table.steps["red"] = ci_steps.Step(name="red", job="linux", run="exit 3", inputs=("b.txt",), reuse=False)
        self.table.steps["a"] = ci_steps.Step(name="a", job="linux", run=self.table.steps["a"].run,
                                              inputs=("a/**",), alone=True)
        store = FakeStore()
        code, out, ran = self.run_job(store)
        self.assertEqual(code, 1, out)
        self.assertNotIn("a", ran)
        self.assertIn("step a skipped: blocking step red failed", out)
        self.assertEqual(store.posts, [])

    def test_every_step_reused_skips_setup(self) -> None:
        self.table.steps.pop("event")
        store = FakeStore()
        self.run_job(store)
        with mock.patch.object(ci_steps, "audited", return_value=False):
            code, out, ran = self.run_job(store)
        self.assertEqual((code, ran), (0, []), out)

    def test_an_audit_runs_the_hit_and_a_fail_evicts(self) -> None:
        self.table.steps.pop("event")
        store = FakeStore()
        self.run_job(store)
        key = self.key("a")
        self.table.steps["a"] = ci_steps.Step(name="a", job="linux", inputs=("a/**",), run="exit 4")
        # A changed run is a new key: no hit. Store a pass under the new key to stand for a flaky pass.
        new_key = self.key("a")
        store.passes[new_key] = {"key": new_key, "run_url": "u"}
        with mock.patch.object(ci_steps, "audited", return_value=True):
            code, out, _ran = self.run_job(store)
        self.assertEqual(code, 1, out)
        self.assertIn("failed its audit", out)
        self.assertNotIn(new_key, store.passes)
        self.assertIn((new_key, "a", "fail", True), store.posts)
        self.assertIn(key, store.passes, "the other key stays")

    def test_a_failure_is_never_stored(self) -> None:
        self.table.steps["a"] = ci_steps.Step(name="a", job="linux", inputs=("a/**",), run="false")
        store = FakeStore()
        code, _out, _ran = self.run_job(store)
        self.assertEqual(code, 1)
        self.assertEqual(store.posts, [])

    def test_from_env(self) -> None:
        self.assertIsNone(ci_steps.StepResults.from_env({}), "outside Actions: off")
        on = {"GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "o/r", "GITHUB_RUN_ID": "9", "GITHUB_RUN_ATTEMPT": "2",
              "GITHUB_EVENT_NAME": "push"}
        s = ci_steps.StepResults.from_env(on)
        self.assertTrue(s.write)
        self.assertEqual(s.meta["run_url"], "https://github.com/o/r/actions/runs/9/attempts/2")
        self.assertIsNone(ci_steps.StepResults.from_env({**on, "CI_STEP_RESULTS": "off"}))
        # Model a hosted runner without inheriting the test machine's local cache socket.
        hosted = {**on, "RUNNER_ENVIRONMENT": "github-hosted", "PRISM_DAEMON_SOCKET": ""}
        self.assertIsNone(ci_steps.StepResults.from_env(hosted))
        configured = {**hosted, "CI_PRISM_AC_URL": "https://cache.invalid"}
        self.assertIsInstance(ci_steps.StepResults.from_env(configured), ci_steps.PrismActionCache)
        event = self.root / "event.json"
        event.write_text(json.dumps({"pull_request": {"head": {"repo": {"full_name": "fork/r"}}}}))
        fork = ci_steps.StepResults.from_env({**on, "GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": str(event)})
        self.assertFalse(fork.write, "a fork's pull request never writes")
        event.write_text(json.dumps({"pull_request": {"head": {"repo": {"full_name": "o/r"}}}}))
        same = ci_steps.StepResults.from_env({**on, "GITHUB_EVENT_NAME": "pull_request", "GITHUB_EVENT_PATH": str(event)})
        self.assertTrue(same.write)

    def test_from_env_off_actions_when_asked(self) -> None:
        pool = {"CI_STEP_RESULTS": "on", "CI_STEP_RESULTS_REPO": "o/r", "CI_STEP_RESULTS_SHA": "abc",
                "CI_STEP_RESULTS_RUN_URL": "http://controller/jobs/7", "CI_STEP_RESULTS_RUNNER": "pool-1"}
        s = ci_steps.StepResults.from_env(pool)
        self.assertTrue(s.write)
        self.assertEqual(s.meta, {"repo": "o/r", "sha": "abc", "run_url": "http://controller/jobs/7", "runner": "pool-1"})
        self.assertFalse(ci_steps.StepResults.from_env({**pool, "CI_STEP_RESULTS_WRITE": "0"}).write)
        self.assertIsNone(ci_steps.StepResults.from_env({"CI_STEP_RESULTS": "auto"}), "off Actions: only on asks")

    def test_with_an_oidc_request_url_the_store_is_the_public_route_with_a_fresh_token(self) -> None:
        # The Linux pool is off the tailnet: its jobs reach the controller's public route with an Actions OIDC token.
        import http.server
        import threading
        seen: list[tuple[str, str, str]] = []

        class Handler(http.server.BaseHTTPRequestHandler):
            minted = 0

            def answer(self, code: int, body: bytes) -> None:
                self.send_response(code)
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                auth = self.headers.get("Authorization", "")
                seen.append((self.command, self.path, auth))
                if self.path.startswith("/github/") and self.headers.get("User-Agent", "").startswith("Python-urllib"):
                    # Cloudflare in front of gh-events.cmux.com: 403, error code 1010, for Python's default agent.
                    return self.answer(403, b"error code: 1010")
                if self.path.startswith("/token"):
                    Handler.minted += 1
                    ok = auth == "bearer req-secret" and "audience=cmux-ci-step-results" in self.path
                    return self.answer(200 if ok else 403, json.dumps({"value": f"tok{Handler.minted}"}).encode())
                if not self.path.startswith("/github/step-results") or not auth.startswith("Bearer tok"):
                    return self.answer(401, b"token refused")
                self.answer(404 if self.command == "GET" else 204, b"")

            do_POST = do_GET

            def log_message(self, *args) -> None:
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        base = f"http://127.0.0.1:{server.server_port}"
        env = {"GITHUB_ACTIONS": "true", "GITHUB_REPOSITORY": "o/r", "GITHUB_EVENT_NAME": "push",
               "ACTIONS_ID_TOKEN_REQUEST_URL": f"{base}/token?api-version=2.0",
               "ACTIONS_ID_TOKEN_REQUEST_TOKEN": "req-secret", "CI_STEP_RESULTS_PUBLIC_URL": base}
        store = ci_steps.StepResults.from_env(env)
        self.assertEqual(store.url, f"{base}/github/step-results")
        self.assertEqual(ci_steps.StepResults.from_env({**env, "CI_STEP_RESULTS_PUBLIC_URL": ""}).url,
                         "https://gh-events.cmux.com/github/step-results")
        no_oidc = {k: v for k, v in env.items() if not k.startswith("ACTIONS_ID_TOKEN")}
        self.assertEqual(ci_steps.StepResults.from_env(no_oidc).url, ci_steps.CONTROLLER + "/v1/ci/step-results")
        self.assertIsNone(store.lookup("0" * 64, "a"))
        store.post("0" * 64, "a", "pass", 1.0)
        server.shutdown()
        server.server_close()
        self.assertEqual(store.error, "", seen)
        self.assertEqual([(m, a) for m, p, a in seen if p.startswith("/github")],
                         [("GET", "Bearer tok1"), ("POST", "Bearer tok2")], "one fresh token per call")
        code, out, _ran = self.run_job(store)
        self.assertNotIn("req-secret", out)
        self.assertNotIn("tok", out.replace("token", ""), "the token never reaches the log")

    def test_an_unreachable_controller_is_a_miss(self) -> None:
        s = ci_steps.StepResults("http://127.0.0.1:9", True, {}, timeout=1)
        self.assertIsNone(s.lookup("0" * 64, "a"))
        s.post("0" * 64, "a", "pass", 1.0)  # no raise

    def test_the_real_table_keys_its_reusable_steps(self) -> None:
        real = ci_steps.load()
        names = [n for n, s in real.steps.items() if ci_steps.reusable(s)]
        self.assertIn("cmux-next-daemon-tests", names)
        self.assertNotIn("ui-review", names)
        files = ci_steps.tracked_files(ROOT)
        tree = ci_steps.head_tree(ROOT)
        if files and tree:
            keys = {ci_steps.step_key(real.steps[n], real, files, tree, None, {}) for n in names}
            self.assertEqual(len(keys), len(names), "every step has its own key")



class JobBlockKeyTest(unittest.TestCase):
    """CI_STEP_KEY_JOB_BLOCK=1: pr-pipeline.yml enters a step's key as its own job block, so the post-merge batch
    reuses passes across workflow edits that cannot change the step (11-28: 34 edits in 34 h, mostly the linux job's
    timeout-minutes; five batches in a row reused 0 of 80-91 linux steps)."""

    WF = textwrap.dedent("""\
        name: pr-pipeline
        on: [push]
        jobs:
          linux:  # the linux job
            runs-on: big
            timeout-minutes: 674
            env:
              A: "1"
            steps:
              - run: ci/run run --job linux  # routed
          mac:
            runs-on: mac
            steps:
              - run: ci/run run --job mac
        """)

    def test_only_what_the_job_runs_moves_its_hash(self) -> None:
        h = ci_steps.job_block_hash
        base = h(self.WF, "linux")
        self.assertIsNotNone(base)
        self.assertIsNone(h(self.WF, "nope"))
        self.assertIsNone(h(self.WF, "name"), "a top-level key is not a job")
        self.assertEqual(h(self.WF.replace("674", "1171"), "linux"), base, "the job's timeout leaves it")
        self.assertEqual(h(self.WF.replace("# routed", "# routed by the table"), "linux"), base)
        self.assertEqual(h(self.WF.replace("        env:", "\n        # why\n        env:"), "linux"), base)
        self.assertEqual(h(self.WF.replace("runs-on: mac", "runs-on: mac2"), "linux"), base, "another job's edit")
        self.assertNotEqual(h(self.WF.replace("runs-on: mac", "runs-on: mac2"), "mac"), h(self.WF, "mac"))
        self.assertNotEqual(h(self.WF.replace('A: "1"', 'A: "2"'), "linux"), base, "its env moves it")
        self.assertNotEqual(h(self.WF.replace("--job linux", "--job linux -v"), "linux"), base, "its run moves it")
        self.assertNotEqual(h(self.WF.replace("runs-on: big", "runs-on: small"), "linux"), base)
        # The workflow's top-level env reaches every job's steps: it moves the hash (a pull request keys by the
        # block since the top-level CI_STEP_KEY_JOB_BLOCK, so an edit there must still miss), its comments do not.
        with_env = self.WF.replace("jobs:\n", 'env:\n  # why\n  G: "1"\njobs:\n')
        self.assertNotEqual(h(with_env, "linux"), base)
        self.assertNotEqual(h(with_env.replace('G: "1"', 'G: "2"'), "linux"), h(with_env, "linux"))
        self.assertEqual(h(with_env.replace("# why", "# why not"), "linux"), h(with_env, "linux"))

    def test_pr_pipeline_keys_by_job_block_like_the_batches(self) -> None:
        """A pull request's steps key by their job block, as the post-merge batches do: keyed by the whole file, any
        job's edit (about one an hour) re-ran every step a pull request's next head had already passed."""
        wf = (ci_steps.ROOT / ci_steps.WORKFLOW_PATH).read_text()
        top = wf.split("\njobs:\n", 1)[0]
        self.assertIn("CI_STEP_KEY_JOB_BLOCK: ${{ vars.CI_STEP_KEY_JOB_BLOCK || '1' }}", top)

    def test_the_variable_gates_it_and_off_keeps_todays_key(self) -> None:
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            (root / ".github" / "workflows").mkdir(parents=True)
            (root / ci_steps.WORKFLOW_PATH).write_text(self.WF)
            self.assertEqual(ci_steps.job_blocks(root, {}, ["linux"]), {})
            self.assertEqual(ci_steps.job_blocks(root, {"CI_STEP_KEY_JOB_BLOCK": "0"}, ["linux"]), {})
            on = ci_steps.job_blocks(root, {"CI_STEP_KEY_JOB_BLOCK": "1"}, ["linux", "linux", "advisory"])
            self.assertEqual(list(on), ["linux"], "a job with no block in the file keeps the blob id")
            self.assertEqual(ci_steps.job_blocks(root / "missing", {"CI_STEP_KEY_JOB_BLOCK": "1"}, ["linux"]), {})
        real = ci_steps.load()
        step = next(s for s in real.steps.values() if ci_steps.reusable(s) and s.job == "linux")
        files = [(ci_steps.WORKFLOW_PATH, "100644", "aaa"), ("ci/run", "100755", "bbb")]
        today = ci_steps.step_key(step, real, files, "t", None, {})
        self.assertEqual(ci_steps.step_key(step, real, files, "t", None, {}, {}), today)
        self.assertEqual(ci_steps.step_key(step, real, files, "t", None, {}, {"mac": "m"}), today)
        moved = ci_steps.step_key(step, real, files, "t", None, {}, {"linux": "x"})
        self.assertNotEqual(moved, today)
        edited = [(ci_steps.WORKFLOW_PATH, "100644", "ccc"), ("ci/run", "100755", "bbb")]
        self.assertEqual(ci_steps.step_key(step, real, edited, "t", None, {}, {"linux": "x"}), moved,
                         "with the block, the file's blob id leaves the key")
        self.assertNotEqual(ci_steps.step_key(step, real, edited, "t", None, {}), today)


class StepEnvTest(unittest.TestCase):
    """A GitHub Actions Linux job builds Rust into a fresh target: rustc's incremental state is never read again and
    filled a pool VM's disk (run 45531606824), so steps there run with CARGO_INCREMENTAL=0."""

    def test_a_linux_actions_runner_turns_incremental_off(self):
        env = ci_steps.step_env({"GITHUB_ACTIONS": "true", "RUNNER_OS": "Linux", "PATH": "/usr/bin"}, "/t")
        self.assertEqual(env["CARGO_INCREMENTAL"], "0")
        self.assertEqual(env["PATH"], f"/t/bin{os.pathsep}/usr/bin")
        self.assertEqual(env["CI_TOOLS"], "/t")

    def test_a_callers_own_setting_wins(self):
        env = ci_steps.step_env({"GITHUB_ACTIONS": "true", "RUNNER_OS": "Linux", "CARGO_INCREMENTAL": "1"}, "/t")
        self.assertEqual(env["CARGO_INCREMENTAL"], "1")

    def test_a_laptop_or_a_mac_runner_keeps_cargos_default(self):
        self.assertNotIn("CARGO_INCREMENTAL", ci_steps.step_env({"PATH": "/usr/bin"}, "/t"))
        self.assertNotIn("CARGO_INCREMENTAL",
                         ci_steps.step_env({"GITHUB_ACTIONS": "true", "RUNNER_OS": "macOS"}, "/t"))


class ChatIndexAndRelayBenchStepMigrationTest(unittest.TestCase):
    def test_chat_index_and_relay_bench_route_at_land_and_skip_feat_cmux_next_prs(self) -> None:
        table = ci_steps.load()
        cases = (
            ("cmux-chat-index-bench", "cmux-chat-index-bench.yml",
             "cmux-tui/crates/cmux-chat-index/src/lib.rs", "cmux-tui/crates/cmux-relay/src/lib.rs"),
            ("cmux-relay-bench", "cmux-relay-bench.yml",
             "cmux-tui/crates/cmux-relay/src/lib.rs", "cmux-tui/crates/cmux-chat-index/src/lib.rs"),
        )
        for step_name, wf_name, hit_path, miss_path in cases:
            with self.subTest(step=step_name):
                step = table.steps[step_name]
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.tier, "push")
                self.assertTrue(step.land_gate)
                self.assertTrue(step.alone)
                self.assertIn("rust", step.needs)
                self.assertIn(step_name, ci_steps.route(table, [hit_path], pr_scope=True).get("linux", []))
                self.assertNotIn(step_name, ci_steps.route(table, [miss_path], pr_scope=True).get("linux", []))
                wf = _safe_load_yaml((ROOT / ".github" / "workflows" / wf_name).read_text(encoding="utf-8"))
                self.assertIn("github.base_ref != 'feat-cmux-next'", str(wf["jobs"]["bench"].get("if", "")))


class SetupTest(unittest.TestCase):
    """A job's `[setup]` runs once before its steps, fills $CI_TOOLS, and fails the job when it fails."""

    def run_job(self, t, job, paths=None, workers=None):
        out = io.StringIO()
        env = {k: v for k, v in os.environ.items() if k != "GITHUB_STEP_SUMMARY"}
        with mock.patch.dict(os.environ, env, clear=True):
            return ci_steps.run_job(t, job, paths, out=out, workers=workers), out.getvalue()

    def test_steps_see_what_setup_made(self) -> None:
        t = table('''
            [setup]
            linux = """
            mkdir -p "$CI_TOOLS/bin"
            printf '#!/bin/sh\\necho made-by-setup\\n' > "$CI_TOOLS/bin/ci-setup-probe"
            chmod +x "$CI_TOOLS/bin/ci-setup-probe"
            """
            [step.a]
            job = "linux"
            run = "ci-setup-probe"
            [step.b]
            job = "linux"
            run = "test -x \\"$CI_TOOLS/bin/ci-setup-probe\\""
        ''')
        code, out = self.run_job(t, "linux")
        self.assertEqual(code, 0, out)
        self.assertIn("made-by-setup", out)
        self.assertEqual(out.count("::group::setup (linux)"), 1)

    def test_steps_read_the_changed_paths(self) -> None:
        t = table('''
            [step.a]
            job = "linux"
            run = "test \\"$(cat \\"$CI_PATHS_FILE\\")\\" = \\"$(printf 'web/a.ts\\nweb/b c.ts')\\""
        ''')
        code, out = self.run_job(t, "linux", ["web/a.ts", "web/b c.ts"])
        self.assertEqual(code, 0, out)
        # An unknown change leaves it unset, which a step reads as "everything changed".
        t = table('''
            [step.a]
            job = "linux"
            run = "test -z \\"${CI_PATHS_FILE:-}\\""
        ''')
        with mock.patch.dict(os.environ, {"CI_PATHS_FILE": "/stale"}):
            code, out = self.run_job(t, "linux", None)
        self.assertEqual(code, 0, out)

    def test_an_unremovable_tool_dir_does_not_fail_green_steps(self) -> None:
        # A sudo zig install left root-owned files in $CI_TOOLS; cleanup raised PermissionError and a job whose
        # steps all passed exited 1 (pr pipeline / linux, run 45474768809).
        t = table('''
            [step.a]
            job = "linux"
            run = "echo step-ok"
        ''')
        real = tempfile.TemporaryDirectory._rmtree

        def rmtree(name, ignore_errors=False, repeated=False):
            if not ignore_errors:
                raise PermissionError(1, "Operation not permitted", name)
            return real(name, ignore_errors=ignore_errors, repeated=repeated)

        with mock.patch.object(tempfile.TemporaryDirectory, "_rmtree", staticmethod(rmtree)):
            code, out = self.run_job(t, "linux")
        self.assertEqual(code, 0, out)
        self.assertIn("step-ok", out)

    def test_a_failed_setup_fails_the_job_and_runs_no_step(self) -> None:
        t = table('''
            [setup]
            linux = "echo no-network; exit 3"
            [step.a]
            job = "linux"
            run = "echo step-ran"
        ''')
        code, out = self.run_job(t, "linux")
        self.assertEqual(code, 1)
        self.assertIn("no-network", out)
        self.assertNotIn("step-ran", out)

    def test_setup_does_not_run_when_no_step_is_routed(self) -> None:
        t = table('''
            [setup]
            linux = "echo setup-ran"
            [step.a]
            job = "linux"
            inputs = ["web/**"]
            run = "true"
        ''')
        code, out = self.run_job(t, "linux", ["docs/x.md"])
        self.assertEqual(code, 0)
        self.assertNotIn("setup-ran", out)

    def test_a_tool_is_made_only_for_a_routed_step_that_needs_it(self) -> None:
        t = table('''
            [tools]
            bun = "mkdir -p \\"$CI_TOOLS/bin\\"; echo made-bun >&2; printf '#!/bin/sh\\\\necho bun-ran\\\\n' > \\"$CI_TOOLS/bin/bun\\"; chmod +x \\"$CI_TOOLS/bin/bun\\""
            node = "echo made-node >&2"
            [step.a]
            job = "linux"
            needs = ["bun"]
            inputs = ["mux/**"]
            run = "bun"
            [step.b]
            job = "linux"
            needs = ["node"]
            inputs = ["workers/**"]
            run = "true"
        ''')
        code, out = self.run_job(t, "linux", ["mux/a.ts"])
        self.assertEqual(code, 0, out)
        self.assertIn("bun-ran", out)
        self.assertEqual(out.count("::group::tool (bun)"), 1)
        self.assertNotIn("made-node", out)
        code, out = self.run_job(t, "linux", ["docs/x.md"])
        self.assertNotIn("made-", out)

    def test_rust_setup_installs_only_when_pinned_components_are_missing(self) -> None:
        cases = {
            "warm mac": ("clippy-aarch64-apple-darwin\nrustfmt-aarch64-apple-darwin", 0, False),
            "warm linux": ("clippy-x86_64-unknown-linux-gnu\nrustfmt-x86_64-unknown-linux-gnu", 0, False),
            "missing clippy": ("rustfmt-x86_64-unknown-linux-gnu", 0, True),
            "missing rustfmt": ("clippy-x86_64-unknown-linux-gnu", 0, True),
            "missing toolchain": ("", 1, True),
        }
        setup = ci_steps.load().tools["rust"]
        for name, (components, query_exit, installs) in cases.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                bin_dir = root / "cargo" / "bin"
                bin_dir.mkdir(parents=True)
                rustup = bin_dir / "rustup"
                rustup.write_text(
                    '#!/bin/sh\n'
                    'case "$*" in\n'
                    '  "component list --toolchain 1.94.0 --installed")\n'
                    '    [ "$RUSTUP_AUTO_INSTALL" = 0 ] || exit 90\n'
                    '    printf "%s\\n" "$COMPONENTS"; exit "$QUERY_EXIT" ;;\n'
                    '  "toolchain install 1.94.0 --profile minimal --component clippy,rustfmt")\n'
                    # The install must hold the host's rustup-home lock: a second taker is refused.
                    f'    {sys.executable} -c "import fcntl, os, sys; fd = os.open(sys.argv[1], os.O_RDWR); '
                    'fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)" "$RUSTUP_HOME/cmux-toolchain.lock" '
                    '2>/dev/null && exit 92\n'
                    '    touch "$INSTALL_RECORD" ;;\n'
                    '  *) exit 91 ;;\n'
                    'esac\n'
                )
                rustup.chmod(0o755)
                marker = root / "installed"
                env = dict(os.environ, CARGO_HOME=str(bin_dir.parent), CI_TOOLS=str(root / "tools"),
                           RUSTUP_HOME=str(root / "rustup-home"),
                           GITHUB_ACTIONS="false", COMPONENTS=components, QUERY_EXIT=str(query_exit),
                           INSTALL_RECORD=str(marker))
                result = subprocess.run(
                    ["bash", "-euo", "pipefail", "-c", setup],
                    env=env, capture_output=True, text=True, timeout=120,  # a hang, not a slow host: 10 s was crossed
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(marker.exists(), installs)
                self.assertTrue((root / "tools" / "bin" / "cargo").is_symlink())

    def test_rust_setup_installs_wait_for_the_rustup_home_lock(self) -> None:
        # Two jobs on one host share the rustup home; rustup empties downloads/ after an install, so one job's
        # install removed the other's .partial (pr pipeline / ios, run 49901504095). An install waits for the lock.
        setup = ci_steps.load().tools["rust"]
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bin_dir = root / "cargo" / "bin"
            bin_dir.mkdir(parents=True)
            rustup = bin_dir / "rustup"
            rustup.write_text(
                '#!/bin/sh\n'
                'case "$*" in\n'
                '  "component list --toolchain 1.94.0 --installed") exit 1 ;;\n'
                '  "toolchain install 1.94.0 --profile minimal --component clippy,rustfmt")\n'
                '    date +%s.%N > "$INSTALL_RECORD" ;;\n'
                '  *) exit 91 ;;\n'
                'esac\n'
            )
            rustup.chmod(0o755)
            home = root / "rustup-home"
            home.mkdir()
            marker = root / "installed"
            holder = subprocess.Popen(
                [sys.executable, "-c", "import fcntl, os, sys, time; fd = os.open(sys.argv[1], os.O_RDWR | os.O_CREAT); "
                 "fcntl.flock(fd, fcntl.LOCK_EX); print('held', flush=True); time.sleep(2)",
                 str(home / "cmux-toolchain.lock")],
                stdout=subprocess.PIPE, text=True)
            try:
                self.assertEqual(holder.stdout.readline().strip(), "held")
                env = dict(os.environ, CARGO_HOME=str(bin_dir.parent), CI_TOOLS=str(root / "tools"),
                           RUSTUP_HOME=str(home), GITHUB_ACTIONS="false", INSTALL_RECORD=str(marker))
                started = time.monotonic()
                result = subprocess.run(["bash", "-euo", "pipefail", "-c", setup],
                                        env=env, capture_output=True, text=True, timeout=120)
                waited = time.monotonic() - started
            finally:
                holder.wait(timeout=10)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertTrue(marker.exists())
            self.assertGreaterEqual(waited, 1.5, "the install ran while another job held the rustup-home lock")

    def test_tools_only_makes_every_routed_steps_tools_and_runs_no_step(self) -> None:
        # A pool image bake warms the caches the tools keep (RUNNER_TOOL_CACHE, CARGO_HOME) without a step.
        t = table('''
            [setup]
            linux = "echo setup-ran"
            [tools]
            bun = "echo made-bun"
            node = "echo made-node"
            [step.a]
            job = "linux"
            needs = ["bun"]
            run = "echo step-a-ran"
            [step.b]
            job = "linux"
            needs = ["node"]
            run = "echo step-b-ran"
        ''')
        out = io.StringIO()
        with mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""}):
            code = ci_steps.run_job(t, "linux", None, None, out, tools_only=True)
        self.assertEqual(code, 0, out.getvalue())
        for want in ("setup-ran", "made-bun", "made-node"):
            self.assertIn(want, out.getvalue())
        self.assertNotIn("-ran\n", out.getvalue().replace("setup-ran\n", ""), "no step ran")

    def test_a_failed_tool_fails_the_job_and_runs_no_step(self) -> None:
        t = table('''
            [tools]
            bun = "echo no-release; exit 4"
            [step.a]
            job = "linux"
            needs = ["bun"]
            run = "echo step-ran"
        ''')
        code, out = self.run_job(t, "linux")
        self.assertEqual(code, 1)
        self.assertIn("no-release", out)
        self.assertNotIn("step-ran", out)

    def test_needs_names_a_tool_of_the_table(self) -> None:
        with self.assertRaises(ci_steps.TableError):
            table('[step.a]\njob = "linux"\nneeds = ["bun"]\nrun = "true"')

    def test_setup_names_a_job_of_the_table(self) -> None:
        with self.assertRaises(ci_steps.TableError):
            table('[setup]\nwindows = "true"\n[step.a]\njob = "linux"\nrun = "true"')

    def test_workers_bound_the_steps_at_once(self) -> None:
        body = "".join(f'[step.s{i}]\njob = "linux"\nrun = "sleep 0.5"\n' for i in range(4))
        start = time.monotonic()
        code, _ = self.run_job(table(body), "linux", workers=1)
        self.assertEqual(code, 0)
        self.assertGreaterEqual(time.monotonic() - start, 2.0)

    def test_the_pr_tier_leaves_push_steps_to_the_push_tier(self) -> None:
        t = table('''
            [step.fast]
            job = "linux"
            run = "true"
            [step.slow]
            job = "linux"
            tier = "push"
            run = "true"
            ''')
        self.assertEqual(ci_steps.route(t, None)["linux"], ["fast", "slow"])
        self.assertEqual(ci_steps.route(t, None, tier="full")["linux"], ["fast", "slow"])
        self.assertEqual(ci_steps.route(t, None, tier="pr")["linux"], ["fast"])
        self.assertEqual(ci_steps.route(table('[step.slow]\njob = "linux"\ntier = "push"\nrun = "true"'), None, tier="pr"), {})
        with self.assertRaisesRegex(ci_steps.TableError, "`tier` is one of"):
            table('[step.a]\njob = "linux"\ntier = "later"\nrun = "true"')

    def test_the_tables_tool_steps_are_push_tier_and_the_workflow_runs_the_pr_tier(self) -> None:
        # web-tests-affected (cmux#63314) provisions bun lazily only when affected web tests are picked, so it declares
        # no eager tool dependency and does not force [tools.bun] on PRs that reach no web test.
        pr_tier_tool_steps = {"memory-per-item", "vm-image-pins", "api-compat-surface", "webviews-checks", "wire-manifest-current", "acpmux-protocol-ir-landing", "wire-files-landing"}  # wire-files-landing: the generated wire files on the change that moves them (#87995, #87048 and #88782 merged without them); acpmux-protocol-ir-landing: the protocol IR check on the PR that moves a JsonSchema type (#77179 merged a stale spec/acpmux-protocol.json); wire-manifest-current: the manifest snapshot tests on the PR that changes a protocol (#81431 merged a stale spec/wire/acpmux.json); #62594: the per-PR memory A/B; vm-image-pins: a land_gate (cmux#65143); api-compat-surface: the snapshot check on the PR that changes the schema (cmux#66085)
        for step in ci_steps.load().steps.values():
            if step.job == "linux" and step.needs:
                self.assertEqual(step.tier, "pr" if step.name in pr_tier_tool_steps else "push", step.name)
        text = (ROOT / ".github/workflows/pr-pipeline.yml").read_text()
        self.assertIn('ci/run run --job linux --tier "$TIER"', text)
        self.assertIn("CI_PR_PIPELINE_TIER", text)
        self.assertIn("full-ci", text)

    def test_the_router_counts_only_the_pr_tier_steps(self) -> None:
        import pr_router
        callees = pr_router.load_manifest()
        files = ["cmux-tui/crates/acpmux/src/lib.rs"]
        self.assertEqual(pr_router.pipeline_tier(set()), "pr")
        self.assertEqual(pr_router.pipeline_tier({"full-ci"}), "full")
        full = pr_router.table_steps(callees["pr-pipeline.yml"], files, tier="full")
        pr = pr_router.table_steps(callees["pr-pipeline.yml"], files, tier="pr")
        self.assertIn("cmux-next-daemon-tests", full)
        self.assertNotIn("cmux-next-daemon-tests", pr)

    def test_alone_is_true_or_false(self) -> None:
        self.assertTrue(table('[step.a]\njob = "linux"\nalone = true\nrun = "true"').steps["a"].alone)
        self.assertFalse(table('[step.a]\njob = "linux"\nrun = "true"').steps["a"].alone)
        with self.assertRaisesRegex(ci_steps.TableError, "`alone` is true or false"):
            table('[step.a]\njob = "linux"\nalone = "yes"\nrun = "true"')

    def test_an_alone_step_starts_after_the_others_end(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            # Each step logs its start and end; an alone step must start only after every other one ended.
            def step(name: str, alone: bool) -> str:
                return (f'[step.{name}]\njob = "linux"\nalone = {str(alone).lower()}\n'
                        f'run = "echo start-{name} >> {tmp}/log; sleep 0.3; echo end-{name} >> {tmp}/log"\n')
            t = table(step("big", True) + step("a", False) + step("b", False) + step("last", True))
            code, out = self.run_job(t, "linux", workers=4)
            self.assertEqual(code, 0, out)
            log = Path(tmp, "log").read_text().split()
        self.assertEqual(sorted(log[:4]), ["end-a", "end-b", "start-a", "start-b"], log)
        self.assertEqual(log[4:], ["start-big", "end-big", "start-last", "end-last"])
        self.assertLess(out.index("::group::a"), out.index("::group::big"), out)
        self.assertLess(out.index("::group::big"), out.index("::group::last"), out)

    def test_remote_is_true_or_false_and_not_alone(self) -> None:
        self.assertTrue(table('[step.a]\njob = "linux"\nremote = true\nrun = "true"').steps["a"].remote)
        with self.assertRaisesRegex(ci_steps.TableError, "`remote` is true or false"):
            table('[step.a]\njob = "linux"\nremote = "yes"\nrun = "true"')
        with self.assertRaisesRegex(ci_steps.TableError, "not both"):
            table('[step.a]\njob = "linux"\nremote = true\nalone = true\nrun = "true"')

    def test_a_remote_step_runs_beside_the_others_without_a_worker(self) -> None:
        # One worker: the remote step must still start before the shared step ends (it takes no worker slot).
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.wait]\njob = "linux"\nremote = true\nrun = "touch {tmp}/wait; sleep 1; test -e {tmp}/busy"\n'
                    f'[step.busy]\njob = "linux"\nrun = "for i in $(seq 50); do test -e {tmp}/wait && break; sleep 0.1; done; '
                    f'test -e {tmp}/wait; touch {tmp}/busy"\n')
            buffer = io.StringIO()
            code = ci_steps.run_job(table(body), "linux", None, out=buffer, workers=1)
            self.assertEqual(code, 0, buffer.getvalue())

    def test_the_test_target_compile_waits_beside_the_batch(self) -> None:
        step = ci_steps.load().steps["swift-test-compile"]
        self.assertTrue(step.remote)
        self.assertFalse(step.alone)

    def test_a_step_that_times_out_beside_others_runs_again_alone(self) -> None:
        # webviews-typecheck ran past its 360 s beside six steps and passed on a rerun (jobs 141297814681,
        # 141217465638, 141123081239): the first try takes too long while a neighbour runs, the second, alone, passes.
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.slow]\njob = "linux"\ntimeout = 1\n'
                    f'run = "if test -e {tmp}/tried; then echo second; else touch {tmp}/tried; sleep 5; fi"\n'
                    f'[step.other]\njob = "linux"\nrun = "sleep 0.2"\n')
            code, out = self.run_job(table(body), "linux", workers=2)
        self.assertEqual(code, 0, out)
        self.assertIn("step slow ran past its 1 s beside other steps, then passed alone", out)
        self.assertIn("second", out)
        self.assertNotIn("::error", out)

    def test_a_step_that_times_out_alone_too_is_red(self) -> None:
        body = ('[step.slow]\njob = "linux"\ntimeout = 1\nrun = "sleep 5"\n'
                '[step.other]\njob = "linux"\nrun = "true"\n')
        start = time.monotonic()
        code, out = self.run_job(table(body), "linux", workers=2)
        self.assertEqual(code, 1, out)
        self.assertLess(time.monotonic() - start, 30, out)
        self.assertEqual(out.count("::group::slow"), 2, out)
        self.assertIn("::error title=slow::step slow ran past its 1 s", out)

    def test_a_contended_timeout_does_not_run_again_once_a_step_failed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.slow]\njob = "linux"\ntimeout = 1\nrun = "echo x >> {tmp}/runs; sleep 5"\n'
                    '[step.red]\njob = "linux"\nrun = "exit 3"\n')
            code, out = self.run_job(table(body), "linux", workers=2)
            self.assertEqual(code, 1, out)
            self.assertEqual(Path(tmp, "runs").read_text().split(), ["x"], out)

    def test_contended_retries_run_at_most_the_cap(self) -> None:
        t = table("".join(f'[step.s{i}]\njob = "linux"\nrun = "true"\n' for i in range(4)))
        results = [ci_steps.Result(t.steps[f"s{i}"], None, 1.0, "") for i in range(4)]
        ran = []
        got = ci_steps.contended_retries(results, lambda s: ran.append(s.name) or ci_steps.Result(s, 0, 0.1, ""),
                                         io.StringIO())
        self.assertEqual(ran, ["s0", "s1"][:ci_steps.CONTENDED_RETRY_MAX])
        self.assertEqual([r.code for r in got], [0] * ci_steps.CONTENDED_RETRY_MAX
                         + [None] * (4 - ci_steps.CONTENDED_RETRY_MAX))

    def test_an_alone_step_is_skipped_once_a_blocking_step_failed(self) -> None:
        # The job is red already and its re-run runs every step: a 15 to 65 minute alone step would only
        # spend the machine (4 of 30 long red linux jobs on 11-24, 16% of their time).
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.big]\njob = "linux"\nalone = true\nrun = "touch {tmp}/big"\n'
                    '[step.red]\njob = "linux"\nrun = "exit 3"\n')
            code, out = self.run_job(table(body), "linux")
            self.assertEqual(code, 1, out)
            self.assertFalse(Path(tmp, "big").exists(), out)
        self.assertIn("step big skipped: blocking step red failed", out)
        self.assertIn("::error title=red::", out)
        self.assertNotIn("step big exited", out)

    def test_remote_does_not_change_a_steps_result_key(self) -> None:
        files = [("ci/run", "100755", "bbb")]
        keys = []
        for extra in ("", "remote = true\n"):
            t = table(f'[step.a]\njob = "linux"\n{extra}run = "true"')
            keys.append(ci_steps.step_key(t.steps["a"], t, files, "t", None, {}))
        self.assertEqual(keys[0], keys[1])

    def test_a_remote_step_runs_beside_the_others_not_after_them(self) -> None:
        # swift-test-compile waited 632 to 788 s on a fleet verdict after every other linux step (it was `alone`).
        # Each step waits on the log line the right order writes before it, not on a sleep: a loaded runner that
        # took 0.4 s to start `big` once read as `big` waiting for `wait` (run 49700138696). A runner that does
        # hold `big` (or `a`) behind `wait` still fails: the wait gives up after 20 s and writes its end first.
        until = "for i in $(seq 400); do grep -qx {line} {log} 2>/dev/null && break; sleep 0.05; done"
        with tempfile.TemporaryDirectory() as tmp:
            log = f"{tmp}/log"
            body = (f'[step.wait]\njob = "linux"\nremote = true\n'
                    f'run = "echo start-wait >> {log}; {until.format(line="start-big", log=log)}; '
                    f'echo end-wait >> {log}"\n'
                    f'[step.a]\njob = "linux"\n'
                    f'run = "{until.format(line="start-wait", log=log)}; echo end-a >> {log}"\n'
                    f'[step.big]\njob = "linux"\nalone = true\nrun = "echo start-big >> {tmp}/log"\n')
            code, out = self.run_job(table(body), "linux", workers=1)
            self.assertEqual(code, 0, out)
            log = Path(tmp, "log").read_text().split()
        self.assertEqual(log[0], "start-wait", log)
        self.assertLess(log.index("start-big"), log.index("end-wait"), log)
        self.assertIn("::group::wait", out)

    def test_a_blocking_failure_stops_a_running_remote_step(self) -> None:
        body = ('[step.wait]\njob = "linux"\nremote = true\ntimeout = 600\nrun = "sleep 60"\n'
                '[step.red]\njob = "linux"\nrun = "sleep 0.3; exit 3"\n')
        start = time.monotonic()
        code, out = self.run_job(table(body), "linux")
        self.assertLess(time.monotonic() - start, 30, out)
        self.assertEqual(code, 1, out)
        self.assertIn("step wait stopped: blocking step red failed", out)

    def test_alone_on_red_lets_a_remote_step_finish(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.wait]\njob = "linux"\nremote = true\nrun = "sleep 0.6; touch {tmp}/wait"\n'
                    '[step.red]\njob = "linux"\nrun = "exit 3"\n')
            buffer = io.StringIO()
            code = ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True)
            out = buffer.getvalue()
            self.assertEqual(code, 1, out)
            self.assertTrue(Path(tmp, "wait").exists(), out)
        self.assertNotIn("stopped: blocking step", out)

    def test_alone_on_red_runs_the_alone_step_after_a_blocking_failure(self) -> None:
        # The post-merge batch has no re-run: on a base that stays red, a skipped alone step would never run.
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.big]\njob = "linux"\nalone = true\nrun = "touch {tmp}/big"\n'
                    '[step.red]\njob = "linux"\nrun = "exit 3"\n')
            buffer = io.StringIO()
            code, out = ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True), buffer.getvalue()
            self.assertEqual(code, 1, out)
            self.assertTrue(Path(tmp, "big").exists(), out)
        self.assertNotIn("skipped: blocking step", out)

    def test_every_post_merge_batch_job_runs_its_alone_steps_on_red(self) -> None:
        for job in ("linux", "mac", "ios"):
            text = (ROOT / f".github/workflows/cmux-next-pr-pipeline-{job}-batch.yml").read_text()
            self.assertEqual(_safe_load_yaml(text)["jobs"][job]["env"]["CI_RUN_ALONE_ON_RED"], "1", job)
        self.assertNotIn("ALONE_ON_RED", (ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        with mock.patch.dict(os.environ, {"CI_RUN_ALONE_ON_RED": "1"}), \
                mock.patch.object(ci_steps, "run_job", return_value=0) as run:
            ci_steps.main(["run", "--job", "linux"])
        self.assertTrue(run.call_args.kwargs["alone_on_red"])

    def test_alone_on_red_skips_an_alone_step_past_the_jobs_budget(self) -> None:
        # Base linux, 11-28: on a red base every routed alone step ran, one after another (28 of 15 to 65
        # minutes), and the job was cancelled at its 85-minute timeout on every run after cmux#64297: no verdict.
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.big]\njob = "linux"\nalone = true\nrun = "touch {tmp}/big"\n'
                    '[step.red]\njob = "linux"\nrun = "exit 3"\n')
            buffer = io.StringIO()
            code = ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True,
                                    alone_deadline=time.time() + 30)
            out = buffer.getvalue()
            self.assertEqual(code, 1, out)
            self.assertFalse(Path(tmp, "big").exists(), out)
        self.assertIn("step big skipped:", out)
        self.assertIn("of the job's budget left (blocking step red failed", out)

    def test_alone_on_red_holds_the_budget_on_a_green_job(self) -> None:
        # Batch 46246862008 (11-29): no blocking step was red before the alone steps, so the budget was never read
        # and they ran 170 min one after another, holding every later batch.
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.big]\njob = "linux"\nalone = true\nrun = "touch {tmp}/big"\n'
                    '[step.green]\njob = "linux"\nrun = "true"\n')
            buffer = io.StringIO()
            code = ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True,
                                    alone_deadline=time.time() + 30)
            out = buffer.getvalue()
            self.assertEqual(code, 0, out)
            self.assertFalse(Path(tmp, "big").exists(), out)
        self.assertIn("step big skipped:", out)
        self.assertIn("no blocking step failed yet", out)

    def test_a_green_job_with_budget_left_runs_its_alone_steps(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.big]\njob = "linux"\nalone = true\nrun = "touch {tmp}/big"\n'
                    '[step.green]\njob = "linux"\nrun = "true"\n')
            buffer = io.StringIO()
            code = ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True,
                                    alone_deadline=time.time() + 3600)
            self.assertEqual(code, 0, buffer.getvalue())
            self.assertTrue(Path(tmp, "big").exists(), buffer.getvalue())

    def test_alone_on_red_cuts_an_alone_step_at_the_jobs_budget(self) -> None:
        body = ('[step.big]\njob = "linux"\nalone = true\ntimeout = 600\nrun = "sleep 60"\n'
                '[step.red]\njob = "linux"\nrun = "exit 3"\n')
        buffer = io.StringIO()
        start = time.monotonic()
        with mock.patch.object(ci_steps, "ALONE_MIN_LEFT", 0):
            code = ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True,
                                    alone_deadline=time.time() + 2)
        out = buffer.getvalue()
        self.assertLess(time.monotonic() - start, 30, out)
        self.assertEqual(code, 1, out)
        self.assertIn("step big was cut at the job's budget", out)
        self.assertNotIn("step big ran past", out)

    def test_alone_on_red_rotates_the_alone_steps_by_turn(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            body = (f'[step.first]\njob = "linux"\nalone = true\nrun = "echo first >> {tmp}/order"\n'
                    f'[step.second]\njob = "linux"\nalone = true\nrun = "echo second >> {tmp}/order"\n'
                    '[step.red]\njob = "linux"\nrun = "exit 3"\n')
            buffer = io.StringIO()
            ci_steps.run_job(table(body), "linux", None, out=buffer, alone_on_red=True,
                             alone_deadline=time.time() + 3600, alone_turn=3)
            self.assertEqual(Path(tmp, "order").read_text().split(), ["second", "first"], buffer.getvalue())

    def test_the_base_workflow_gives_its_alone_steps_a_budget_inside_the_job_timeout(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-base-linux.yml").read_text())
        job = wf["jobs"]["linux"]
        run = next(s for s in job["steps"] if str(s.get("name", "")).startswith("Run the routed"))
        self.assertEqual(run["env"]["CI_RUN_ALONE_ON_RED"], "1")
        self.assertEqual(run["env"]["CI_ALONE_TURN"], "${{ github.run_number }}")
        budgets = [int(m) for m in re.findall(r"CI_ALONE_DEADLINE=\$\(\( *start \+ (\d+) \* 60 *\)\)", run["run"])]
        self.assertEqual(len(budgets), 2, run["run"])
        self.assertLess(budgets[0], budgets[1])
        # The post steps (Name the merges: 3 minutes) and the record job need the rest.
        # The job's bound is its matrix leg's (cmux#65852 sized the linux leg at 330 minutes).
        self.assertEqual(job["timeout-minutes"], "${{ matrix.minutes }}")
        leg = next(leg for leg in job["strategy"]["matrix"]["include"] if leg["job"] == "linux")
        self.assertLessEqual(budgets[1] + 5, leg["minutes"])

    def test_the_post_merge_linux_batch_gives_its_alone_steps_a_budget(self) -> None:
        # Batch linux rows ran every alone step serially on a red job: 176 and 207+ min, the second cancelled with
        # no verdict (jobs 141198680755, 141246839536).
        wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-pr-pipeline-linux-batch.yml").read_text())
        job = wf["jobs"]["linux"]
        run = next(s for s in job["steps"] if str(s.get("name", "")).startswith("Run the routed"))
        self.assertEqual(job["env"]["CI_RUN_ALONE_ON_RED"], "1")
        self.assertEqual(run["env"]["CI_ALONE_TURN"], "${{ github.run_number }}")
        self.assertIn("CI_ALONE_DEADLINE=$(( $(date +%s) + CI_ALONE_BUDGET_MINUTES * 60 ))", run["run"])
        m = re.search(r"\|\| '(\d+)' \}\}$", run["env"]["CI_ALONE_BUDGET_MINUTES"])
        self.assertIsNotNone(m, run["env"]["CI_ALONE_BUDGET_MINUTES"])
        # Inside post_merge_batch.py's bound for a running batch with no judge, with the parallel steps' time to spare.
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import post_merge_batch
        self.assertLessEqual(int(m.group(1)) + 60, post_merge_batch.RUNNING_STALL_MINUTES)
        self.assertLess(ci_steps.ALONE_MIN_LEFT, int(m.group(1)) * 60)

    def test_a_failed_alone_step_skips_the_alone_steps_after_it(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            body = ('[step.first]\njob = "linux"\nalone = true\nrun = "exit 2"\n'
                    f'[step.second]\njob = "linux"\nalone = true\nrun = "touch {tmp}/second"\n'
                    '[step.ok]\njob = "linux"\nrun = "true"\n')
            code, out = self.run_job(table(body), "linux")
            self.assertEqual(code, 1, out)
            self.assertFalse(Path(tmp, "second").exists(), out)
        self.assertIn("step second skipped: blocking step first failed", out)

    def test_a_skipped_step_reads_skipped_in_the_summary(self) -> None:
        step = ci_steps.Step(name="big", job="linux", run="true", alone=True)
        red = ci_steps.Step(name="red", job="linux", run="false")
        summary = ci_steps.report([ci_steps.Result(red, 1, 1.0, ""), ci_steps.Result(step, 0, 0.0, "", skipped=True)],
                                  "linux", io.StringIO(), logs=False)
        self.assertIn("| big | yes | ", summary)
        self.assertRegex(summary, r"\| big \|.*\| skipped \|")

class PipelineTest(unittest.TestCase):
    """pr-pipeline.yml runs the table's linux job through ci/run; pr-router.yml starts it from the table."""

    def test_a_step_that_builds_a_ghostty_vt_crate_needs_zig(self) -> None:
        # ghostty-vt-sys builds libghostty-vt from the ghostty-next submodule with Zig, and only the zig tool
        # initializes that submodule. wire-lockstep-peers tested cmux-remote with needs = ["rust"] and passed only
        # while a zig step shared its shard; in a shard without one the post-merge batch went red on
        # "ghostty-next is missing build.zig" (2026-12-13).
        crates = set()
        for manifest in (ROOT / "cmux-tui" / "crates").glob("*/Cargo.toml"):
            text = manifest.read_text()
            if re.search(r"^ghostty-vt(-sys)?\s*(=|\.)", text, re.M) and "name = \"ghostty-vt" not in text:
                crates.add(re.search(r'^name = "([^"]+)"', text, re.M).group(1))
        self.assertIn("cmux-remote", crates)
        missing = []
        for name, step in ci_steps.load().steps.items():
            built = set(re.findall(r"cargo (?:\+\S+ )?(?:test|build|run|nextest run|clippy)\b[^\n]*?-p ([\w-]+)", step.run))
            if built & crates and "zig" not in step.needs:
                missing.append(f"{name}: builds {sorted(built & crates)}")
        self.assertEqual(missing, [], "needs zig (and so the ghostty-next submodule)")

    def test_a_change_to_the_pipeline_routes_every_step(self) -> None:
        t = table('[step.a]\njob = "linux"\ninputs = ["web/**"]\nrun = "true"')
        for path in ci_steps.PIPELINE_PATHS:
            with self.subTest(path=path):
                self.assertTrue((ROOT / path).is_file(), "PIPELINE_PATHS names a file of this tree")
                self.assertEqual(ci_steps.route(t, ["docs/x.md", path]), {"linux": ["a"]})
        self.assertEqual(ci_steps.route(t, ["docs/x.md"]), {})

    def test_the_entry_is_the_runner(self) -> None:
        entry = ROOT / "ci" / "run"
        self.assertTrue(os.access(entry, os.X_OK), "ci/run is executable")
        run = subprocess.run([str(entry), "route", "--paths-file", os.devnull], cwd=ROOT, capture_output=True,
                             text=True, timeout=60)
        self.assertEqual(run.returncode, 0, run.stderr)
        # An empty change routes only the steps with no inputs: the advisory lints.
        self.assertEqual(set(json.loads(run.stdout)), {"advisory"})

    def test_every_linux_step_has_inputs_and_blocks(self) -> None:
        # A linux step with no inputs would start a runner on every head: say so with `inputs = ["**"]`.
        for step in ci_steps.load().steps.values():
            if step.job == "linux":
                with self.subTest(step=step.name):
                    self.assertTrue(step.inputs)
                    self.assertTrue(step.blocks)
                    self.assertTrue(step.title and step.about)

    def test_the_workflow_runs_the_linux_job_on_the_merge_commit(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        self.assertEqual(set(wf.get("on", wf.get(True))), {"workflow_call"})
        self.assertEqual(wf["permissions"], {})
        job = wf["jobs"]["linux"]
        self.assertEqual(job["permissions"], {"contents": "read", "id-token": "write", "actions": "read"},
                         "id-token mints the step-result store's OIDC token; actions reads tooling-tests' base verdict")
        checkout = job["steps"][0]
        self.assertEqual(checkout["with"]["fetch-depth"], 2)
        self.assertIs(checkout["with"]["persist-credentials"], False)
        runs = [i for i, s in enumerate(job["steps"]) if "ci/run run --job linux" in s.get("run", "")]
        self.assertEqual(len(runs), 1)
        # After it only failure-only uploads: a fixit-compile patch (the web-typecheck step's), for the cmuxterm-hq
        # reconciler, which reads a run's `fixit-compile-*` artifacts, and a failed web test shard's JUnit report.
        after = job["steps"][runs[0] + 1:]
        self.assertEqual([s["name"] for s in after], ["Upload the fixit-compile patch"] + [
            f"Upload the web test JUnit report (shard {n})" for n in range(1, 5)])
        for upload in after:
            self.assertEqual(upload["if"], "${{ failure() && !cancelled() }}")
            self.assertTrue(upload["uses"].startswith("actions/upload-artifact@"))
            self.assertEqual(upload["with"]["if-no-files-found"], "ignore")
        self.assertEqual(after[0]["if"], "${{ failure() && !cancelled() }}")
        self.assertTrue(after[0]["uses"].startswith("actions/upload-artifact@"))
        self.assertTrue(after[0]["with"]["name"].startswith("fixit-compile-"))
        self.assertEqual(after[0]["with"]["path"], "${{ runner.temp }}/fixit-compile")
        self.assertEqual(after[0]["with"]["if-no-files-found"], "ignore")

    def test_the_router_starts_it_only_when_a_step_is_routed(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import pr_router

        callees = {"pr-pipeline.yml": pr_router.load_manifest()["pr-pipeline.yml"]}
        # mac and ios run after merge (pr_router.json table_why, cmuxterm-hq docs/findings/2026-11-25-ci-value.md).
        self.assertEqual(callees["pr-pipeline.yml"]["table_jobs"], ["linux", "web-browser"])
        self.assertIs(callees["pr-pipeline.yml"].get("draft"), True, "a fast-track (full-tier) head still runs it")

        def started(files, **pr):
            event = {"action": "synchronize", "pull_request": pr}
            return pr_router.route(event, callees, files)

        start, why = started(["web/app/lib/indexnow.ts"])
        self.assertEqual(start, ["pr-pipeline.yml"])
        self.assertIn("indexnow", why["pr-pipeline.yml"])
        self.assertEqual(started(["docs/x.md"])[0], [])
        # A cheap head (a draft) starts none of its jobs, even when the changed files are unknown.
        start, why = started(["web/app/lib/indexnow.ts"], draft=True)
        self.assertEqual(start, [])
        self.assertIn("cheap tier", why["pr-pipeline.yml"])
        self.assertEqual(started(None, draft=True)[0], [])
        self.assertEqual(started(None)[0], ["pr-pipeline.yml"])
        # Under --pr-scope a whole-tree `**` routes nothing, so tt-ci-step-table runs on a pull request only through
        # tooling-tests-5's named inputs: a change to the table or a workflow routes it.
        for path in ("ci/steps.toml", ".github/workflows/pr-router.yml"):
            with self.subTest(path=path):
                self.assertIn("tooling-tests-5", ci_steps.route(ci_steps.load(ci_steps.TABLE), [path], pr_scope=True)["linux"])
        # A ready head into feat-cmux-next is cheap until ready-to-land or full-ci is added; either runs it on that head.
        # ready-to-land stays on for later heads; full-ci is one-shot (CI_FULL_CI_ONE_SHOT=0 makes it sticky).
        repo = {"full_name": "manaflow-ai/cmux"}
        web = ["web/app/lib/indexnow.ts"]

        def ready(action, labels, added=""):
            event = {"action": action, "pull_request": {
                "draft": False, "labels": [{"name": n} for n in labels],
                "base": {"ref": "feat-cmux-next", "repo": repo}, "head": {"repo": repo}}}
            if added:
                event["label"] = {"name": added}
            # The land rule on, as pr-router.yml's CI_LAND_TIER defaults it.
            return pr_router.route(event, callees, web,
                                   decided=pr_router.head_tier.tier("pull_request", event, land_switch="1"))

        start, why = ready("synchronize", [])
        self.assertEqual(start, [])
        self.assertIn("cheap tier", why["pr-pipeline.yml"])
        for label in ("ready-to-land", "full-ci"):
            with self.subTest(label=label):
                self.assertEqual(ready("labeled", [label], label)[0], ["pr-pipeline.yml"])
        self.assertEqual(ready("synchronize", ["ready-to-land"])[0], ["pr-pipeline.yml"])
        with mock.patch.dict(os.environ, {"CI_FULL_CI_ONE_SHOT": "1"}):
            start, why = ready("synchronize", ["full-ci"])
            self.assertEqual(start, [])
            self.assertIn("cheap tier", why["pr-pipeline.yml"])
            self.assertEqual(ready("labeled", ["full-ci", "dev-build"], "dev-build")[0], [])
        with mock.patch.dict(os.environ, {"CI_FULL_CI_ONE_SHOT": "0"}):
            self.assertEqual(ready("synchronize", ["full-ci"])[0], ["pr-pipeline.yml"])
        draft_full_ci = {"action": "labeled", "label": {"name": "full-ci"},
                         "pull_request": {"draft": True, "labels": [{"name": "full-ci"}]}}
        self.assertEqual(pr_router.route(draft_full_ci, callees, web)[0], ["pr-pipeline.yml"])
        self.assertEqual(started(["ci/steps.toml"])[0], ["pr-pipeline.yml"])
        # A table the router cannot read starts the pipeline: it routes more, never less.
        self.assertIsNone(pr_router.table_steps(callees["pr-pipeline.yml"], ["docs/x.md"], ROOT / "no-such.toml"))
        with tempfile.TemporaryDirectory() as tmp:
            for body in ("not toml [", 'setup = "x"\n[jobs]\nlinux = "l"', '[jobs]\nlinux = "l"\n[step]\na = 1'):
                with self.subTest(body=body):
                    bad = Path(tmp) / "steps.toml"
                    bad.write_text(body)
                    self.assertIsNone(pr_router.table_steps(callees["pr-pipeline.yml"], ["docs/x.md"], bad))

    def test_the_router_names_the_routed_table_jobs(self) -> None:
        import pr_router

        callees = {"pr-pipeline.yml": pr_router.load_manifest()["pr-pipeline.yml"]}
        routed = pr_router.table_jobs_routed
        # `security-holes` (inputs ["**"]) routes every change to linux, so linux is in every list; web-browser
        # starts only for a browser step's inputs.
        self.assertEqual(routed(callees, ["webviews/src/app.tsx"]), ["linux", "web-browser"])
        self.assertEqual(routed(callees, ["scripts/ci/notify-indexnow.py"]), ["linux"])
        self.assertEqual(routed(callees, ["web/app/page.tsx"]), ["linux", "web-browser"])
        self.assertEqual(routed(callees, ["docs/x.md"]), ["linux"])
        # Unknown changes or an unreadable table run every routed job. mac and ios are not routed on a pull
        # request since 2026-11-26: their steps run after merge (cmuxterm-hq docs/findings/2026-11-25-ci-value.md).
        self.assertEqual(routed(callees, None), ["linux", "web-browser"])
        self.assertEqual(routed(callees, ["docs/x.md"], ROOT / "no-such.toml"), ["linux", "web-browser"])
        # Every job runs only on a full-tier head: a cheap head's change routes none of them.
        swift = ["Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionRegistry.swift"]
        self.assertNotIn("mac", routed(callees, swift))
        self.assertIn("linux", routed(callees, swift))
        self.assertEqual(routed(callees, swift, full=False), [])
        self.assertEqual(routed(callees, None, full=False), [])
        self.assertEqual(pr_router.FULL_TIER_JOBS, ("linux", "web-browser", "mac", "ios"))
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            with mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(out)}):
                pr_router.write_outputs(["pr-pipeline.yml"], {}, ["webviews/a.ts"], ["web-browser"])
            self.assertIn('table=["web-browser"]\n', out.read_text())
        router = _safe_load_yaml((ROOT / ".github/workflows/pr-router.yml").read_text())
        self.assertEqual(router["jobs"]["route"]["outputs"]["table"], "${{ steps.route.outputs.table }}")
        self.assertEqual(router["jobs"]["pipeline"]["with"], {
            "jobs": "${{ needs.route.outputs.pipeline_jobs || '' }}",
            "only": "${{ needs.route.outputs.only || '' }}", "defer_web_browser": True,
            "ios_fast_skip": "${{ needs.route.outputs.ios_fast_skip == 'true' }}",
            "kit": "${{ needs.route.outputs.kit == 'true' }}"})

    def test_browser_suites_run_on_a_pr_only_with_full_ci(self) -> None:
        """NOW's pr_verdict, 2026-11-26 08:57Z: `pr router / pr pipeline / web-browser` ended 3 of the newest 20 PR
        verdicts. A PR routes the web-browser job only with `full-ci`; base pushes run its suites (ci-web.yml)."""
        import pr_router

        callees = {"pr-pipeline.yml": pr_router.load_manifest()["pr-pipeline.yml"]}
        config = callees["pr-pipeline.yml"]
        web = ["webviews/src/app.tsx"]
        self.assertEqual(pr_router.FULL_CI_ONLY_JOBS, ("web-browser",))
        with mock.patch.dict(os.environ, {"CI_PR_BROWSER_FULL_CI_ONLY": "1"}):
            self.assertEqual(pr_router.table_jobs_routed(callees, web, full_ci=False), ["linux"])
            self.assertEqual(pr_router.table_jobs_routed(callees, None, full_ci=False), ["linux"])
            self.assertEqual(pr_router.table_jobs_routed(callees, web, full_ci=True), ["linux", "web-browser"])
            browser = {s.name for s in ci_steps.load().steps.values() if s.job == "web-browser"}
            self.assertFalse(browser & set(pr_router.table_steps(config, web, full_ci=False) or []))
            self.assertTrue(browser & set(pr_router.table_steps(config, web, full_ci=True) or []))
            # The ready-to-land head (full tier) without full-ci routes no browser step either.
            event = {"action": "labeled", "label": {"name": "ready-to-land"},
                     "pull_request": {"draft": False, "labels": [{"name": "ready-to-land"}]}}
            start, why = pr_router.route(event, callees, web, decided=("full", "ready-to-land"))
            self.assertNotIn("web-browser", why.get("pr-pipeline.yml", ""))
            event = {"action": "labeled", "label": {"name": "full-ci"},
                     "pull_request": {"draft": False, "labels": [{"name": "full-ci"}]}}
            start, why = pr_router.route(event, callees, web, decided=("full", "full-ci"))
            self.assertIn("pr-pipeline.yml", start)
            self.assertIn("react-apps-check", why["pr-pipeline.yml"])
            # land-judge's lane-VM pulse: full-ci added and taken off 2 s later, so the `labeled` payload no longer
            # lists it. It is the land handoff (the full tier starts) but routes no browser step.
            pulse = {"action": "labeled", "label": {"name": "full-ci"},
                     "pull_request": {"draft": False, "labels": [{"name": "merge-train"}]}}
            self.assertFalse(pr_router.full_ci_kept(pulse))
            self.assertTrue(pr_router.full_ci_kept(event))
            start, why = pr_router.route(pulse, callees, web, decided=("full", "full-ci"))
            self.assertIn("pr-pipeline.yml", start)
            self.assertFalse(browser & set(why["pr-pipeline.yml"].removeprefix("routes ").split(", ")))
            self.assertTrue(set(why["pr-pipeline.yml"].removeprefix("routes ").split(", ")) - browser)
        # The repository variable turns it off.
        with mock.patch.dict(os.environ, {"CI_PR_BROWSER_FULL_CI_ONLY": "0"}):
            self.assertEqual(pr_router.table_jobs_routed(callees, web, full_ci=False), ["linux", "web-browser"])
        router = _safe_load_yaml((ROOT / ".github/workflows/pr-router.yml").read_text())
        env = next(s for s in router["jobs"]["route"]["steps"] if s.get("id") == "route")["env"]
        self.assertEqual(env["CI_PR_BROWSER_FULL_CI_ONLY"], "${{ vars.CI_PR_BROWSER_FULL_CI_ONLY || '1' }}")

    def test_each_pipeline_job_runs_only_when_routed(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        on = wf.get("on", wf.get(True))
        self.assertEqual(on["workflow_call"]["inputs"]["jobs"]["default"], "")
        table_jobs = set(ci_steps.load().jobs) - {"advisory", "verdict"}
        # A job that runs some of a table job's steps on a machine of its own (`--only`), beside that job: the kit's
        # macOS swift test beside the ios job's simulator leg (IosJobTest).
        splits = {"ios-macos": ("ios", ["ios-kit-macos"])}
        # No gateway head start for the ios job: its request key is per runner, so it never shared a build.
        self.assertNotIn("ios-ffi-fleet", wf["jobs"])
        for name, job in wf["jobs"].items():
            if name == "android":
                self.assertEqual(job["if"], "${{ !inputs.web_browser_only && contains(fromJSON(inputs.jobs || '[]'), 'android') }}")
                self.assertEqual(job["uses"], "./.github/workflows/cmux-android-parity.yml")
                self.assertEqual(job["permissions"], {"contents": "read"})
                self.assertNotIn("android", on["workflow_call"]["inputs"])
                continue
            if name == "mac-fallback":
                continue  # MacFallbackTest: it runs on a linux step's request, not on the router's
            if name in ("ios-fast-runner", "ios-fast"):
                continue  # tests/test_ci_ios_fast_verdict.py: the additive fast iOS verdict plans from the diff itself
            if name in splits:
                table_job, only = splits[name]
                with self.subTest(split=name):
                    self.assertEqual(job["if"], f"${{{{ {PIPELINE_KIT_ON_A_PULL_REQUEST} || ({PIPELINE_NO_PULL_REQUEST} && "
                                                f"(inputs.jobs == '' || contains(fromJSON(inputs.jobs), '{table_job}'))) }}}}")
                    runs = [s["run"] for s in job["steps"] if f"ci/run run --job {table_job} " in s.get("run", "")]
                    self.assertEqual(runs, [f'ci/run run --job {table_job} ${{PATHS_FILE:+--paths-file "$PATHS_FILE"}} '
                                            f'--only {" ".join(only)}'])
                    self.assertEqual(job["steps"][0]["with"]["fetch-depth"], 2)
                    self.assertIs(job["steps"][0]["with"]["persist-credentials"], False)
                    steps = [ci_steps.load().steps[n] for n in only]
                    self.assertTrue(all(s.job == table_job and s.alone for s in steps))
                    need = ci_steps.SETUP_TIMEOUT + ci_steps.TOOL_TIMEOUT + sum(s.timeout for s in steps)
                    self.assertGreaterEqual(job["timeout-minutes"] * 60, need)
                continue
            elsewhere = {n for split, only in splits.values() if split == name for n in only}
            with self.subTest(job=name):
                self.assertIn(name, table_jobs, "a pr-pipeline.yml job is a job of ci/steps.toml")
                routed = f"inputs.jobs == '' || contains(fromJSON(inputs.jobs), '{name}')"
                if name in PIPELINE_LAND_TIER_JOBS:
                    # The land tier (#54886's condition and label guard): runs only at the head handed to land.
                    deferred = "!inputs.defer_web_browser && " if name == "web-browser" else ""
                    tier = PIPELINE_LINUX_LAND_TIER if name == "linux" else PIPELINE_HEAVY_LAND_TIER
                    never = (f"{PIPELINE_KIT_ON_A_PULL_REQUEST} || {PIPELINE_NO_PULL_REQUEST} && "
                             if name in PIPELINE_NEVER_ON_A_PULL_REQUEST else "")
                    self.assertEqual(job["if"], f"${{{{ {never}{deferred}({routed}) && {tier} && {PIPELINE_LABEL_GUARD} }}}}")
                else:
                    self.assertEqual(job["if"], f"${{{{ {routed} }}}}")
                runs = [s for s in job["steps"] if f"ci/run run --job {name} " in s.get("run", "")]
                self.assertEqual(len(runs), 1)
                self.assertEqual(job["steps"][0]["with"]["fetch-depth"], 2)
                self.assertIs(job["steps"][0]["with"]["persist-credentials"], False)
                # The mac and ios jobs run on a Mac (MacJobTest and IosJobTest hold their labels); every other
                # job on linux's, except web-browser's overflow (test_the_pipeline_job_runs_on_the_persistent_pool).
                if name not in ("mac", "ios"):
                    self.assertEqual(job["runs-on"], PIPELINE_WEB_BROWSER_RUNS_ON if name == "web-browser"
                                     else PIPELINE_LINUX_RUNS_ON)
                steps = [s for s in ci_steps.load().steps.values() if s.job == name and s.name not in elsewhere]
                # A named step's first line exits 0 unless `ci/run step` named it, so a routed job spends no budget on it.
                steps = [s for s in steps if not (s.klass == "named" and s.run.strip().splitlines()[0].startswith(
                    f'[ "${{CI_STEP_NAMED:-}}" = {s.name} ] || '))]
                self.assertGreaterEqual(job["timeout-minutes"] * 60, longest_run(steps))

    def test_the_changed_paths_are_nul_separated(self) -> None:
        # Without -z git quotes a non-ASCII path, which then matches no step's inputs: green, nothing run.
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        runs = [s.get("run", "") for s in wf["jobs"]["linux"]["steps"]]
        self.assertTrue(any("git diff --name-only --no-renames -z " in run for run in runs))
        with tempfile.TemporaryDirectory() as tmp:
            listed = Path(tmp) / "paths"
            listed.write_bytes("skills/caf\u00e9/SKILL.md\0a b.txt\0".encode())
            self.assertEqual(ci_steps.read_paths(str(listed)), ["skills/caf\u00e9/SKILL.md", "a b.txt"])
            listed.write_text("a.txt\nb.txt\n")
            self.assertEqual(ci_steps.read_paths(str(listed)), ["a.txt", "b.txt"])

    def test_a_steps_log_prints_when_it_ends(self) -> None:
        # A job cut by its own timeout still shows the steps that finished: nothing waits for the last one.
        seen: list[str] = []
        real = ci_steps.report

        def late_report(results, job, out=sys.stdout, logs=True):
            seen.append(out.getvalue())
            return real(results, job, out, logs)

        t = table('''
            [step.one]
            job = "linux"
            run = "echo said-by-one"
            blocks = true
            inputs = ["**"]
        ''')
        out = io.StringIO()
        with mock.patch.object(ci_steps, "report", late_report), mock.patch.dict(os.environ, {"GITHUB_STEP_SUMMARY": ""}):
            self.assertEqual(ci_steps.run_job(t, "linux", None, out=out), 0)
        self.assertIn("::group::one\nsaid-by-one\n::endgroup::", seen[0])
        self.assertEqual(out.getvalue().count("::group::one"), 1)

    def test_the_router_check_names_a_runner_that_does_not_import(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import pr_router

        with mock.patch.object(pr_router, "ci_steps", None):
            problems = pr_router.check(pr_router.load_manifest(), pr_router.ENTRY.read_text(), pr_router.ENTRY.parent)
        self.assertTrue(any("does not import" in p for p in problems), problems)

    def test_the_router_checks_out_the_table(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-router.yml").read_text())
        # The checkout, wherever it sits (the job-deadline step, #67214, comes first).
        checkout = next(s for s in wf["jobs"]["route"]["steps"] if s.get("uses", "").startswith("actions/checkout"))
        sparse = checkout["with"]["sparse-checkout"].split()
        self.assertIn("ci/steps.toml", sparse)
        self.assertIn("scripts/ci/ci_steps.py", sparse)

    def test_every_sparse_table_checkout_loads_the_table(self) -> None:
        # From #67120 the route job's sparse checkout lacked ci/test-reads.txt (a step's `inputs_from`), so
        # ci_steps.load raised there and the landing gates routed none: #67655 and #67751 merged past
        # next-base-red-classifier. Every sparse checkout holding the table must hold every file it reads.
        # A BUILT_INPUTS name is built as the table loads, not read from the checkout (and never committed).
        steps = [s for s in ci_steps.load().steps.values() if s.inputs_from and s.inputs_from not in ci_steps.BUILT_INPUTS]
        if not steps:
            self.skipTest("every `inputs_from` is built (ci_steps.BUILT_INPUTS); no checkout reads one")
        found = 0
        for wf_path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            wf = _safe_load_yaml(wf_path.read_text()) or {}
            for job_name, job in (wf.get("jobs") or {}).items():
                for step in job.get("steps") or []:
                    sparse = ((step.get("with") or {}).get("sparse-checkout") or "").split()
                    if "ci/steps.toml" not in sparse:
                        continue
                    found += 1
                    for table_step in steps:
                        with self.subTest(workflow=wf_path.name, job=job_name, step=table_step.name):
                            if table_step.inputs_from in ci_steps.BUILT_INPUTS:
                                # Built as the table loads: the checkout holds what builds it.
                                missing = [e for e in ci_steps.BUILT_INPUTS_SPARSE if e not in sparse]
                                self.assertEqual(missing, [], f"{wf_path.name} {job_name}: the sparse checkout holds "
                                                 f"ci/steps.toml but not what builds {table_step.inputs_from}")
                                continue
                            # A directory pattern (`ci/steps.d/`, non-cone) holds every file under it.
                            held = table_step.inputs_from in sparse or any(
                                entry.endswith("/") and table_step.inputs_from.startswith(entry) for entry in sparse)
                            self.assertTrue(held, f"{wf_path.name} {job_name}: the sparse checkout holds ci/steps.toml "
                                                  f"but not {table_step.inputs_from}, so ci_steps.load raises there")
        self.assertGreaterEqual(found, 5)

    # The committed `inputs_from` lists left: the cargo steps' crate-graph reads (cargo_step_reads.py). Shrink only.
    COMMITTED_READ_LISTS = {
        "ci/steps.d/acpmux-icount.reads",
        "ci/steps.d/acpmux-skew-matrix.reads",
        "ci/steps.d/agent-pane-real-acpmux.reads",
        "ci/steps.d/cmux-next-idle-wakeups.reads",
        "ci/steps.d/ios-matrix-protocol.reads",
    }

    def test_no_new_committed_read_map(self) -> None:
        """A derived `inputs_from` list in git drifts whenever the base is merged into a pull request and refuses it
        until someone regenerates it by hand (ci/test-reads.txt, ci/shell-guard-reads.txt: cmux#75659 three hand
        regenerations in six hours). Leo, 2026-10-21: "don't commit generatable files". A new one is built as the
        table loads (ci_steps.BUILT_INPUTS) and gitignored."""
        tracked = set(subprocess.run(["git", "-C", str(ROOT), "ls-files"], capture_output=True, text=True,
                                     check=True).stdout.splitlines())
        for step in ci_steps.load().steps.values():
            if not step.inputs_from:
                continue
            with self.subTest(step=step.name, inputs_from=step.inputs_from):
                if step.inputs_from in ci_steps.BUILT_INPUTS:
                    self.assertNotIn(step.inputs_from, tracked, "a built `inputs_from` is never committed")
                else:
                    self.assertIn(step.inputs_from, self.COMMITTED_READ_LISTS,
                                  "a new committed `inputs_from` list: add its builder to ci_steps.BUILT_INPUTS")
        self.assertFalse({p for p in tracked if p.startswith("ci/") and p.endswith("-reads.txt")},
                         "a committed ci/*-reads.txt map: build it in ci_steps.BUILT_INPUTS instead")

    def test_an_unreadable_table_runs_the_whole_gate_route(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import pr_router

        callees = {"pr-pipeline.yml": {"table_jobs": ["linux"]}}
        decided = ("cheap", pr_router.head_tier.LAND_AFFECTED_REASON + ": the full tier runs once an hour")
        with mock.patch.object(pr_router, "table_error", return_value="step x: `inputs_from` y is not a file"):
            gates, reason = pr_router.landing_gates(callees["pr-pipeline.yml"], ["scripts/ci/pr_router.py"],
                                                    table=ROOT / "no-such-table.toml")
            self.assertIn("does not load", reason)
            self.assertTrue(pr_router.head_tier.land_affected(decided))
            table, only = pr_router.nightly_gate_table(callees, ["scripts/ci/pr_router.py"], decided,
                                                       ["pr-pipeline.yml"], [])
        self.assertIn("linux", table)
        self.assertEqual(only, [], "an unreadable table must run the linux job's whole route, not a subset")

    def test_the_replaced_workflows_are_gone(self) -> None:
        for name in ("indexnow-tests.yml", "vendored-agent-cursor.yml", "r2-upload-tests.yml",
                     "cmux-skill-contract.yml", "ci-cache-receipts.yml", "automation-bench.yml",
                     "cloud-vm-image-lock.yml"):
            self.assertFalse((ROOT / ".github/workflows" / name).exists(), f"{name}: the step table runs it")

    def test_the_moved_pull_request_triggers_are_gone(self) -> None:
        # These keep their push, dispatch or post-merge runs; a pull request runs them as steps of the table.
        moved = {"labels-sync.yml": "labels-manifest",
                 "cmux-next-shim-cpp.yml": "shim-cpp", "cmux-next-chromium-currency.yml": "chromium-currency",
                 "swift-acpmux-protocol.yml": "swift-acpmux-protocol",
                 "app-platform.yml": "app-platform", "ci-artifact-transport.yml": "ci-artifact-transport",
                 "cloud-vm-image-lock.yml": "cloud-vm-image-lock", "mux.yml": "mux",
                 "automation-bench.yml": "automation-bench",
                 "repair-nightly-appcast-content-types.yml": "repair-nightly-appcast",
                 "cmux-next-remote-daemon.yml": "remote-daemon-packaging",
                 "risk-tier-tests.yml": "risk-tier-tests", "app-store-shelf.yml": "app-store-shelf"}
        steps = ci_steps.load().steps
        for name, step in moved.items():
            with self.subTest(workflow=name):
                path = ROOT / ".github/workflows" / name
                # ci-artifact-transport.yml ran only on pushes to main, so feat-cmux-next has no copy.
                if path.exists():
                    wf = _safe_load_yaml(path.read_text())
                    self.assertNotIn("pull_request", wf.get("on", wf.get(True)), "the step table runs it")
                self.assertEqual(steps[step].job, "linux")
        self.assertNotIn("validate", _safe_load_yaml((ROOT / ".github/workflows/labels-sync.yml").read_text())["jobs"])
        # web-complexity.yml also ran for pull requests into main, which the table does not serve: it keeps those.
        wf = _safe_load_yaml((ROOT / ".github/workflows/web-complexity.yml").read_text())
        self.assertEqual(wf.get("on", wf.get(True))["pull_request"]["branches-ignore"], ["feat-cmux-next"])
        self.assertEqual(steps["web-complexity"].job, "linux")
        # These keep their pull requests into other bases; each moved job skips only feat-cmux-next's.
        # The land tier (tests/test_head_tier.py) wraps it: the condition, then the land condition and label guard.
        for name, job, step in (("cmux-vm-clients.yml", "sdk", "cmux-vm-sdk"),
                                ("cmux-vm-clients.yml", "rust", "cmux-vm-clients-rust"),
                                ("cmux-next-crash-class.yml", "crash-class", "cmux-next-crash-class"),
                                ("cmux-cloud-cli.yml", "test", "cmux-cloud-cli"),
                                ("cmux-vm-cloud.yml", "check", "cmux-vm-cloud")):
            with self.subTest(workflow=name, job=job):
                wf = _safe_load_yaml((ROOT / ".github/workflows" / name).read_text())
                on = wf.get("on", wf.get(True))
                self.assertIn("pull_request", on)
                self.assertEqual(on["pull_request"].get("branches-ignore"), ["feat-cmux-next"],
                                 f"{name}: moved to ci/steps.toml; exclude feat-cmux-next at the pull_request trigger so GitHub starts no no-op run")
                # An agent gate (#67787) may wrap it: `${{ (<agent author>) && (<the condition>) }}`.
                whole = gh_expressions.STRIPPED.fullmatch(wf["jobs"][job]["if"])
                cond = wf["jobs"][job]["if"] if whole is None else "${{ " + re.sub(
                    r"^\(!startsWith\(github\.event_name, 'pull_request'\) \|\| \(.*?\)\)\) && \(", "", whole.group(1))
                self.assertTrue(cond.startswith(
                    "${{ (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next') && "),
                    wf["jobs"][job]["if"])
                self.assertEqual(steps[step].job, "linux")
                on = wf.get("on", wf.get(True))
                self.assertEqual(set(steps[step].inputs) - {".github/workflows/" + name},
                                 set(on["pull_request"]["paths"]) - {".github/workflows/" + name})
        # The cargo steps run alone, so their compile does not raise the shared wave bound.
        for step in ("cmux-vm-clients-rust", "cmux-cloud-cli", "app-store-shelf"):
            with self.subTest(step=step):
                self.assertTrue(steps[step].alone)
                self.assertIn("rust", steps[step].needs)
        self.assertIn("zig", steps["app-store-shelf"].needs)
        self.assertIn("bash scripts/ci/app-store-shelf-check.sh", steps["app-store-shelf"].run)
        self.assertIn("python3 tests/test_risk_tier.py", steps["risk-tier-tests"].run)
        self.assertIn("crash-class-gate.sh", steps["cmux-next-crash-class"].run)
        # ci-guards.yml's submodule guard skips only feat-cmux-next's pull requests; every gitlink routes its step.
        wf = _safe_load_yaml((ROOT / ".github/workflows/ci-guards.yml").read_text())
        self.assertEqual(wf["jobs"]["workflow-guard-submodule-forward-only"]["if"],
                         "${{ github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next' }}")
        self.assertEqual(steps["submodule-forward-only"].job, "linux")
        gitlinks = re.findall(r"^\s*path = (\S+)$", (ROOT / ".gitmodules").read_text(), re.M)
        self.assertTrue(gitlinks)
        self.assertLessEqual({".gitmodules", *gitlinks}, set(steps["submodule-forward-only"].inputs))
        # ci-web.yml's web-typecheck keeps its route and skips only feat-cmux-next's pull requests; what routed it
        # (web_subareas.py's typecheck subarea) routes the step.
        wf = _safe_load_yaml((ROOT / ".github/workflows/ci-web.yml").read_text())
        self.assertTrue(wf["jobs"]["web-typecheck"]["if"].endswith(
            "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next') }}"))
        typecheck = steps["web-typecheck"]
        self.assertEqual(typecheck.job, "linux")
        self.assertIn("bun run typecheck", typecheck.run)
        self.assertIn("fixit_compile.py run --kind tsc", typecheck.run)
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import web_subareas

        for path in ("web/app/page.tsx", "web/services/x.ts", "web/next-env.d.ts", "web/scripts/a.mjs",
                     "web/package.json", "web/tsconfig.json", "web/bun.lock", "web/messages/fr.json",
                     ".github/workflows/ci-web.yml", "scripts/ci/web_subareas.py"):
            with self.subTest(path=path):
                self.assertTrue(web_subareas.classify_paths([path]).typecheck)
                self.assertTrue(ci_steps.routed(typecheck, [path]))
        # cmux-next-guards.yml's security-holes job judged every pull request (gitleaks reads any file), so its step's
        # inputs are `**` and any change routes it; the job skips feat-cmux-next's pull requests (the base matched exactly).
        wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())
        self.assertTrue(wf["jobs"]["security-holes"]["if"].startswith(  # then the land tier (test_head_tier.py)
                        "${{ ((github.event.action != 'ready_for_review') && (github.event_name == 'pull_request' && "
                        "(github.base_ref != 'feat-cmux-next' || github.workflow == 'docs-only fallback'))) && "),
                        wf["jobs"]["security-holes"]["if"])
        holes = steps["security-holes"]
        self.assertEqual(holes.job, "linux")
        self.assertEqual(holes.inputs, ("**",))
        self.assertTrue(holes.blocks)
        for path in ("a.txt", "web/app/page.tsx", "Sources/App.swift", ".github/workflows/x.yml"):
            with self.subTest(path=path):
                self.assertTrue(ci_steps.routed(holes, [path]))
        # A docs-only change alone does not start the pipeline for it, as the job's docs-only path filter did not.
        import pr_router
        callee = pr_router.load_manifest()["pr-pipeline.yml"]
        self.assertEqual(pr_router.table_steps(callee, ["docs/x.md"]), [])
        self.assertIn("security-holes", pr_router.table_steps(callee, ["docs/x.md", "a.txt"]))
        self.assertIn("security-holes", pr_router.table_steps(callee, ["a.txt"]))
        for command in ("ratchet.py zizmor --base HEAD^1 --head HEAD", "ratchet.py gitleaks --base HEAD^1 --head HEAD",
                        "tests/test_static_analysis_ratchet.py", "tests/test_ci_linux_single_size.py",
                        "tests/test_ci_no_single_size_pins.py", "CMUX_STATIC_ANALYSIS_BLOCKING=1"):
            self.assertIn(command, holes.run)
        # One failed command does not stop the others, as the job's `!cancelled()` steps did.
        self.assertEqual(holes.run.count("|| status=1"), 4)
        self.assertIn('exit "$status"', holes.run)
        guards = wf["jobs"]
        # tooling-tests: on a feat-cmux-next pull request (not the fallback's call) the job keeps only the tt- steps the
        # linux job cannot run; tooling-tests-1..5 carry every other tt- step's command, each behind the job's selection.
        route = next(s for s in guards["tooling-tests"]["steps"] if s.get("id") == "setup-tooling-route")
        staying = ("tt-remote-p10k", "tt-cli-path-folder-access", "tt-webviews-tests-per-file", "tt-web-lint-prepush", "tt-tailnet")
        self.assertIn('[ "${GITHUB_BASE_REF:-}" = feat-cmux-next ] && [ "$GITHUB_WORKFLOW" != "docs-only fallback" ]',
                      route["run"])
        self.assertIn("for id in " + " ".join(staying) + "; do", route["run"])
        shards = sorted((n for n in steps if re.fullmatch(r"tooling-tests-\d+", n)), key=lambda n: int(n.rsplit("-", 1)[1]))
        self.assertEqual(shards, [f"tooling-tests-{i}" for i in range(1, len(shards) + 1)])
        tooling = [steps[n] for n in shards]
        carried = re.findall(r"^if want (tt-[\w-]+); then", "\n".join(s.run for s in tooling), re.M)
        tt_ids = [s["id"] for s in guards["tooling-tests"]["steps"] if s.get("id", "").startswith("tt-")]
        self.assertEqual(carried, [i for i in tt_ids if i not in staying])
        for step in tooling:
            with self.subTest(step=step.name):
                # `**` routes it on every change; named inputs after it are what route it under --pr-scope.
                self.assertEqual((step.job, step.inputs[0], step.alone), ("linux", "**", False))
                self.assertTrue(all("**" not in g for g in step.inputs[1:]), step.inputs)
                self.assertLessEqual(step.timeout, 360)
                self.assertIn("tooling_steps.py route --workflow .github/workflows/cmux-next-guards.yml --job tooling-tests",
                              step.run)
        # The job's base-red skip comes with them: while tooling-tests is red on the base, the linux job leaves
        # tooling-tests-N out of its run (not passed, so no skip is stored as a pass), and fails open.
        linux = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())["jobs"]["linux"]
        decide = next(s for s in linux["steps"] if s.get("id") == "tooling-tests-base-red")
        self.assertIn('scripts/ci/base_red_skip.py decide --workflow cmux-next-guards.yml --job "tooling-tests"',
                      decide["run"])
        self.assertIs(decide["continue-on-error"], True)
        # The linux job may overflow on a pull request, so it holds no secret: the read goes out as github.token
        # (#67012's own App token stays on the owned decides).
        self.assertEqual(decide["env"], {"GH_TOKEN": "${{ github.token }}"})
        for part in ("github.event_name == 'pull_request'", "format('{0}', vars.CI_SKIP_WHILE_BASE_RED) != '0'",
                     "!(contains(github.event.pull_request.labels.*.name, 'full-ci') && (github.event.pull_request.base.ref != 'feat-cmux-next' || (github.event.action == 'labeled' && github.event.label.name == 'full-ci') || (vars.CI_FULL_CI_ONE_SHOT || '1') == '0'))"):
            self.assertIn(part, decide["if"])
        run = next(s for s in linux["steps"] if s.get("id") == "run")
        self.assertEqual(run["env"]["TOOLING_TESTS_BASE_RED"], "${{ steps.tooling-tests-base-red.outputs.base_red }}")
        self.assertEqual(run["env"]["CI_TOOLING_TESTS_PR_SCOPE"], "${{ vars.CI_TOOLING_TESTS_PR_SCOPE || '1' }}")
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "ci").mkdir()
            fake = Path(tmp) / "ci" / "run"
            fake.write_text('#!/bin/sh\nif [ "$1" = route ]; then [ -n "$ROUTE" ] && printf %s "$ROUTE"; exit $?; fi\n'
                            'echo "ran: $*"\n')
            fake.chmod(0o755)

            def ran(red: str, route: str) -> str:
                env = dict(os.environ, TOOLING_TESTS_BASE_RED=red, ROUTE=route, TIER="pr")
                # The linux job's own env leaks in on CI: a landing head's ROUTER_ONLY (the nightly gate) took the
                # other branch of the script under test (#70923's red, run 46580508536).
                for leaked in ("PATHS_FILE", "ROUTER_ONLY", "CI_PR_PIPELINE_LINUX_PR_SCOPE"):
                    env.pop(leaked, None)
                return subprocess.run(["bash", "-e", "-c", run["run"]], cwd=tmp, env=env, capture_output=True,
                                      text=True, check=True).stdout

            routed = json.dumps({"linux": ["shellcheck", "tooling-tests-1", "web-tests-1", "tooling-tests-12"]})
            self.assertIn("ran: run --job linux --tier pr --only shellcheck web-tests-1\n", ran("true", routed))
            self.assertEqual(ran("false", routed), "ran: run --job linux --tier pr\n")
            self.assertEqual(ran("", routed), "ran: run --job linux --tier pr\n")
            self.assertEqual(ran("true", ""), "ran: run --job linux --tier pr\n", "an unread route runs every step")
            self.assertNotIn("ran:", ran("true", json.dumps({"linux": ["tooling-tests-1"]})))
        # ci-web.yml's diff-sidecar-check keeps its route and runs as the table step on feat-cmux-next pull requests,
        # while docs-only fallback still runs the reusable job directly.
        diff_wf = _safe_load_yaml((ROOT / ".github/workflows/ci-web.yml").read_text())
        self.assertTrue(diff_wf["jobs"]["diff-sidecar-check"]["if"].endswith(
            "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next' || github.workflow == 'docs-only fallback') }}"))
        diff_step = steps["diff-sidecar-check"]
        self.assertEqual(diff_step.job, "linux")
        self.assertEqual(diff_step.timeout, 300)
        self.assertEqual(diff_step.needs, ("bun", "rust"))
        for path in ("Native/DiffSidecar/src/server.rs", "cmux-tui/crates/cmux-git/src/lib.rs",
                     "webviews/src/diff/view.ts", "webviews/package.json", ".github/workflows/ci-web.yml",
                     "scripts/ci/web_subareas.py"):
            with self.subTest(path=path):
                self.assertTrue(ci_steps.routed(diff_step, [path]))
        self.assertFalse(ci_steps.routed(diff_step, ["web/app/page.tsx"]))
        for command in ("bun install --frozen-lockfile", "rustup toolchain install 1.98.1",
                        "run-diff-sidecar-cargo.sh fmt", "run-diff-sidecar-cargo.sh clippy",
                        "run-diff-sidecar-cargo.sh test", "generate-diff-sidecar-types.sh --check"):
            self.assertIn(command, diff_step.run)
        self.assertGreaterEqual(diff_step.run.count("|| status=1"), 3)
        self.assertIn("lint_status=1", diff_step.run)
        # ci-web.yml's web-tests matrix and web-production-build run as table steps on feat-cmux-next pull requests
        # only; the jobs still run on a push, a dispatch and a pull request into any other base.
        web_jobs = diff_wf["jobs"]
        for job in ("web-tests", "web-production-build"):
            with self.subTest(job=job):
                self.assertTrue(web_jobs[job]["if"].endswith(
                    "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next') }}"))
        # The shard list is every shard unless a post-merge probe names one (only: web-tests-N, cmux#66350).
        shard = web_jobs["web-tests"]["strategy"]["matrix"]["shard"]
        self.assertIn("'[\"1/4\",\"2/4\",\"3/4\",\"4/4\"]') }}", shard)
        for n in range(1, 5):
            self.assertIn(f"inputs.only == 'web-tests-{n}' && '[\"{n}/4\"]'", shard)
        pipeline = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        uploads = {s.get("with", {}).get("name"): s for s in pipeline["jobs"]["linux"]["steps"] if "uses" in s}
        for shard in range(1, 5):
            step = steps[f"web-tests-{shard}"]
            with self.subTest(step=step.name):
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.timeout, 360)
                self.assertTrue(step.alone)
                self.assertEqual(step.needs, ("bun",))
                self.assertEqual(step.title, f"Web tests ({shard}/4)")
                self.assertTrue(step.run.lstrip().startswith(
                    "python3 -I scripts/ci/web_subareas.py has unit_tests || exit 0"))
                self.assertIn('flock "$CI_TOOLS/bun-install.lock" bun install --frozen-lockfile', step.run)
                self.assertIn(f"./scripts/run-tests.sh --shard {shard}/4 --reporter=junit", step.run)
                self.assertIn(f'report_dir="$RUNNER_TEMP/web-test-junit/shard{shard}"', step.run)
                self.assertIn('exit "$status"', step.run)
                upload = uploads[f"web-test-junit-shard{shard}-attempt${{{{ github.run_attempt }}}}"]
                self.assertEqual(upload["if"], "${{ failure() && !cancelled() }}")
                self.assertEqual(upload["with"]["path"], f"${{{{ runner.temp }}}}/web-test-junit/shard{shard}/junit.xml")
                for path in ("web/app/page.tsx", "web/tests/foo.test.ts", "CHANGELOG.md",
                             "config/iroh/managed-relay-catalog.json", "scripts/ci/web_subareas.py"):
                    self.assertTrue(ci_steps.routed(step, [path]), path)
                self.assertFalse(ci_steps.routed(step, ["webviews/src/main.ts"]))
        build = steps["web-production-build"]
        self.assertEqual(build.job, "linux")
        self.assertEqual(build.timeout, 360)
        # next build writes web/.next/types and web/next-env.d.ts, which the web-typecheck step reads.
        self.assertTrue(build.alone)
        self.assertEqual(build.needs, ("bun",))
        self.assertTrue(build.run.lstrip().startswith(
            "python3 -I scripts/ci/web_subareas.py has production_build || exit 0"))
        self.assertIn('flock "$CI_TOOLS/bun-install.lock" bun install --frozen-lockfile', build.run)
        self.assertIn("bun run vercel-build", build.run)
        build_env = next(s["env"] for s in web_jobs["web-production-build"]["steps"] if s.get("run") == "bun run vercel-build")
        for key, value in build_env.items():
            self.assertIn(f"export {key}={value}", build.run)
        for path in ("web/app/page.tsx", "bun.lock", "vercel.json", "package.json"):
            self.assertTrue(ci_steps.routed(build, [path]), path)
        # These workflows keep the pull_request trigger for a macOS job; the moved Linux job skips it, and
        # a pull request runs it as a step of the table with the same command.
        jobs = {("agent-brands.yml", "drift"): "agent-brands-drift",
                ("terminal-hang-diagnostics.yml", "release-gate"): "terminal-hang-release-gate"}
        for (name, job), step in jobs.items():
            with self.subTest(workflow=name, job=job):
                wf = _safe_load_yaml((ROOT / ".github/workflows" / name).read_text())
                condition = str(wf["jobs"][job]["if"])  # the land tier may wrap it (tests/test_head_tier.py)
                self.assertTrue(condition == "github.event_name != 'pull_request'"
                                or condition.startswith("${{ (github.event_name != 'pull_request') && "), condition)
                runs = [s["run"] for s in wf["jobs"][job]["steps"] if "run" in s]
                self.assertEqual(runs, [steps[step].run])
                self.assertEqual(steps[step].job, "linux")
        # cmux-next-pr-autofix.yml's generated-drift job keeps its docs-only fallback runs; a pull request into
        # feat-cmux-next runs the generated-drift step, judged by the base's generated_outputs.py.
        autofix = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-pr-autofix.yml").read_text())["jobs"]
        self.assertIn(
            "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next' || github.workflow == 'docs-only fallback')",
            autofix["generated-drift"]["if"])
        drift = steps["generated-drift"]
        self.assertEqual((drift.job, drift.inputs), ("linux", ("**",)))
        self.assertLessEqual(drift.timeout, 360)
        self.assertIn("git show 'HEAD^1:scripts/cmux-next/generated_outputs.py'", drift.run)
        self.assertIn("generated-drift-ok", drift.run)
        self.assertIn('generated_outputs.py" drift --changed', drift.run)
        # test-ios.yml's package-conventions-lint job keeps its push, dispatch and other-base runs; a pull request
        # into feat-cmux-next runs its tests and its gate as two steps, routed by detect-ios-changes' should_lint list.
        ios = _safe_load_yaml((ROOT / ".github/workflows/test-ios.yml").read_text())["jobs"]
        # #61489 wrapped the whole condition in `!cancelled() && !failure() && ... (...)`; the skip clause stays its
        # last conjunct, inside that wrap.
        self.assertRegex(ios["package-conventions-lint"]["if"],
                         r"&& \(github\.event_name != 'pull_request' \|\| github\.base_ref != 'feat-cmux-next'\)\)* }}$")
        lint_run = next(s["run"] for s in ios["package-conventions-lint"]["steps"] if "run" in s)
        tests_step, gate = steps["package-conventions-tests"], steps["package-conventions-gate"]
        for line in tests_step.run.strip().splitlines():
            self.assertIn(line, lint_run)
        self.assertIn("scripts/ci/package-conventions-gate.sh", gate.run)
        self.assertIn("python3 scripts/ci/pr_added_namespace_types.py || exit 1", gate.run)
        self.assertIn("namespace-lint-override", gate.run)
        # --namespace-fix rewrites files: the gate runs alone, in a worktree of its own.
        self.assertTrue(gate.alone)
        self.assertIn('git worktree add --detach "$tree" HEAD', gate.run)
        self.assertEqual(tests_step.inputs, gate.inputs)
        for step in (tests_step, gate):
            self.assertEqual(step.job, "linux")
            self.assertLessEqual(step.timeout, 360)
            for path in ("Packages/iOS/CmuxKit/Sources/A.swift", "ios/App.swift", "scripts/lint_swift_namespaces.py",
                         "scripts/ci/pr_owned_findings.py", "scripts/lint-namespace-types-ratchet.txt"):
                self.assertTrue(ci_steps.routed(step, [path]), (step.name, path))
            for path in ("web/app/page.tsx", "cmux-tui/src/main.rs", "scripts/ci/pr_router.py"):
                self.assertFalse(ci_steps.routed(step, [path]), (step.name, path))

    def test_the_fleet_artifact_edge_tests_run_as_a_step_into_feat_cmux_next(self) -> None:
        # Slice 16: fleet-artifact-cdn.yml's test job keeps its other pull requests, main pushes and the dispatch
        # deploy; a pull request into feat-cmux-next runs its commands as the fleet-artifact-cdn-test step.
        wf = _safe_load_yaml((ROOT / ".github/workflows/fleet-artifact-cdn.yml").read_text())
        on = wf.get("on", wf.get(True))
        self.assertEqual(on["pull_request"]["branches-ignore"], ["feat-cmux-next"])
        self.assertEqual(on["push"]["branches"], ["main"])
        self.assertIn("workflow_dispatch", on)
        self.assertEqual(wf["jobs"]["deploy"]["needs"], "test")
        job = wf["jobs"]["test"]
        step = ci_steps.load().steps["fleet-artifact-cdn-test"]
        self.assertEqual((step.job, step.needs), ("linux", ("node",)))
        self.assertFalse(step.alone)
        self.assertLessEqual(step.timeout, min(360, job["timeout-minutes"] * 60))
        self.assertEqual(set(step.inputs), set(on["pull_request"]["paths"]))
        for s in job["steps"]:
            if "run" in s:
                self.assertIn(f"cd {s['working-directory']}\n{s['run']}", step.run)
        for path in ("workers/fleet-artifacts/src/index.mjs", "workers/fleet-artifacts/test/worker.test.mjs",
                     ".github/workflows/fleet-artifact-cdn.yml"):
            self.assertTrue(ci_steps.routed(step, [path]), path)
        for path in ("workers/ci-artifacts/src/index.ts", "workers/device-hub/src/index.ts", "web/app/page.tsx"):
            self.assertFalse(ci_steps.routed(step, [path]), path)

    def test_a_step_that_runs_bun_or_node_says_so(self) -> None:
        # The tools come from [tools], only for a routed step that lists them; nothing else puts bun or node
        # on the linux job's PATH, and the runner image is not assumed to hold either.
        table = ci_steps.load()
        self.assertEqual(sorted(table.tools), ["bun", "go", "node", "rust", "valgrind", "zig", "zlib"])
        wants_bun = {"app-platform", "mux", "automation-bench", "cloud-vm-image-lock", "cmux-vm-schema-gate", "cmux-vm-sdk", "iroh-v2-backend", "web-complexity",
                     "web-typecheck", "webviews-typecheck", "web-lint-hook-tests", "diff-sidecar-check", "web-tests-1", "web-tests-2", "web-tests-3",
                     "web-tests-4", "vm-image-pins", "web-production-build", "cmux-vm-cloud", "webviews-checks", "intro-walk-check"}
        wants_node = {"ci-artifact-worker", "cmux-vm-check", "cmux-vm-schema-gate", "fleet-artifact-cdn-test", "iroh-v2-backend", "page-strings", "web-complexity",
                      "webviews-typecheck", "web-lint-hook-tests", "cmux-vm-cloud", "webviews-checks", "intro-walk-check"}
        self.assertEqual(table.steps["remote-daemon-packaging"].needs, ("go",))
        self.assertEqual(table.steps["web-tests-affected"].needs, ())
        self.assertIn("scripts/ci/ensure-bun.sh 1.4.4", table.steps["web-tests-affected"].run)
        for name, step in table.steps.items():
            if step.job != "linux":
                continue
            with self.subTest(step=name):
                self.assertEqual("bun" in step.needs, name in wants_bun)
                self.assertEqual("node" in step.needs, name in wants_node)
                words = set(re.findall(r"[A-Za-z0-9_./-]+", step.run))
                if words & {"npm", "npx", "node"}:
                    self.assertIn("node", step.needs)
                if words & {"bun"} and "scripts/ci/ensure-bun.sh" not in step.run:
                    self.assertIn("bun", step.needs)

    def test_the_artifact_transport_halves_split_on_workers_ci_artifacts(self) -> None:
        steps = ci_steps.load().steps
        self.assertEqual(steps["ci-artifact-worker"].inputs, ("workers/ci-artifacts/**",))
        self.assertIn("workers/ci-artifacts/**", steps["ci-artifact-transport"].inputs)
        self.assertEqual(steps["ci-artifact-transport"].needs, ())

    def test_the_pipeline_job_runs_on_the_persistent_pool(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        self.assertEqual(wf["jobs"]["linux"]["runs-on"], PIPELINE_LINUX_RUNS_ON)
        self.assertEqual(wf["jobs"]["web-browser"]["runs-on"], PIPELINE_WEB_BROWSER_RUNS_ON)

    def test_the_shim_step_runs_every_cpp_script(self) -> None:
        run = ci_steps.load().steps["shim-cpp"].run
        scripts = sorted((ROOT / "scripts" / "cmux-next").glob("test-*-cpp.sh"))
        self.assertGreaterEqual(len(scripts), 10)
        for script in scripts:
            with self.subTest(script=script.name):
                self.assertIn(f"./scripts/cmux-next/{script.name}", run)

    def test_two_at_once_is_never_longer_than_its_bound(self) -> None:
        # run_job's pool, played out: the next step starts on whichever of the two workers is free first.
        def play(order: list[int]) -> int:
            workers = [0, 0]
            for timeout in order:
                workers[workers.index(min(workers))] += timeout
            return max(workers)

        rng = random.Random(1)
        for _ in range(2000):
            timeouts = [rng.choice((5, 60, 120, 300, 900, 1800)) for _ in range(rng.randint(1, 40))]
            self.assertLessEqual(play(timeouts), two_at_once(timeouts), timeouts)
        # Each of the two limits is reached: the longest step last, when both workers have just come free; and one pair.
        self.assertEqual(play([300, 300, 900]), two_at_once([300, 300, 900]))
        self.assertEqual(play([600, 1800]), two_at_once([600, 1800]))
        self.assertEqual(two_at_once([]), 0)

    def test_the_job_timeout_covers_setup_and_every_step(self) -> None:
        linux = [s for s in ci_steps.load().steps.values() if s.job == "linux"]
        # A contended timeout runs again alone: the CONTENDED_RETRY_MAX longest shared steps, once more each.
        shared = sorted((s.timeout for s in linux if not s.alone and not s.remote), reverse=True)
        need = longest_run(linux) + sum(shared[:ci_steps.CONTENDED_RETRY_MAX])
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        # A fixed ceiling every concurrent pull request shares (no per-step bump to conflict on); this fails only
        # once the table outgrows it.
        self.assertEqual(wf["jobs"]["linux"]["timeout-minutes"], LINUX_JOB_CEILING_MINUTES)
        self.assertGreaterEqual(LINUX_JOB_CEILING_MINUTES * 60, need)


class MacJobTest(unittest.TestCase):
    """The `mac` job: cmux-next.yml's swift-canary and fast-tier jobs on a feat-cmux-next pull request, folded into
    the table (CI v2 step 11). Leo, 2026-11-24: "how about finishing up our borg/ci v2? did we finish all 27+
    things?"
    """

    # Paths cmux_next_route.py routes to the fast tier or the canary, one or more of each kind of input it reads.
    ROUTED = (
        "Packages/macOS/CmuxNext/Sources/CmuxNextActions/ActionRegistry.swift",
        "Packages/macOS/CmuxNext/Package.swift",
        "scripts/cmux-next/fast-tier.py",
    )

    def test_it_runs_on_an_owned_mac_and_a_fork_on_a_github_hosted_runner(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        self.assertEqual(
            wf["jobs"]["mac"]["runs-on"],
            "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.event_name == 'pull_request' && "
            "github.event.pull_request.head.repo.full_name != github.repository && 'macos-26' || "
            "'cmux-mac' }}")

    def test_its_mac_setup_steps_keep_their_names(self) -> None:
        # owned_pool_rescue.py reads "Select Xcode"; the lease's holder lives as long as the workflow step.
        job = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())["jobs"]["mac"]
        names = [s.get("name") for s in job["steps"]]
        for name in ("Route the Mac tiers", "Select Xcode", "Keep Swift package builds on this owned Mac",
                     "Restore the CmuxNext build", "Upload fast-tier timing receipt"):
            with self.subTest(name=name):
                self.assertIn(name, names)
        self.assertLess(names.index("Route the Mac tiers"), names.index("Select Xcode"))
        self.assertLess(names.index("Restore the CmuxNext build"),
                        names.index("Run the routed mac steps (ci/steps.toml)"))
        upload = job["steps"][names.index("Upload fast-tier timing receipt")]
        self.assertEqual(upload["with"]["name"],
                         "cmux-next-fast-tier-receipt-${{ github.run_id }}-attempt-${{ github.run_attempt }}")

    def test_each_step_asks_the_router_first(self) -> None:
        table = ci_steps.load()
        mac_steps = [step for step in table.steps.values() if step.job == "mac"]
        steps = [step for step in mac_steps if step.klass == "pr"]
        named = [step for step in mac_steps if step.klass == "named"]
        self.assertLessEqual({"chat-renderer-placement", "lifecycle-accounts-walk"}, {step.name for step in named})
        # The accounts walk (#70592) checks the published NIGHTLY, not the change: it runs only by name (`ci/run step`
        # sets CI_STEP_NAMED), so a routed mac job (a pipeline change, an unknown diff) skips it on its first line.
        first = table.steps["lifecycle-accounts-walk"].run.strip().splitlines()[0]
        self.assertTrue(first.startswith('[ "${CI_STEP_NAMED:-}" = lifecycle-accounts-walk ] || '), first)
        self.assertTrue(first.endswith("exit 0; }"), first)
        # head-compile.sh's verdict tests on macOS awk (the compile-check-fleet job reads verdicts on a Mac): routed by
        # their own named files alone, no glob and no Swift tier, so the router has nothing to narrow.
        named_only = {"chat-renderer-placement", "chat-renderer-placement-reserved", "lifecycle-accounts-walk",
                      "swift-isolation-typecheck"}
        own_files = {"head-compile-verdicts-macos", "proof-video-frame-timing"}
        own_inputs = {"ci-target-graph", "zsh-head-watch"}
        # The stable Assets.car check (#72876), measure Swift probe typecheck, CmuxVNC Apple integration
        # tests, CmuxAgentBrands build, Apple-only auth refresh suites, and terminal hang phase attribution
        # run on a Mac routed by their own files/globs, with no fast-tier Swift build setup.
        own_catalog = {"agent-brands-swift", "auth-refresh-tests", "cmux-vnc", "ios-stable-assets-car",
                       "measure-swift-typecheck", "terminal-hang-phase-attribution"}
        self.assertEqual(sorted(step.name for step in steps),
                         ["agent-brands-swift", "auth-refresh-tests", "ci-target-graph", "cmux-vnc",
                          "head-compile-verdicts-macos", "ios-stable-assets-car", "mac-fast-tier",
                          "measure-swift-typecheck", "proof-video-frame-timing",
                          "terminal-hang-phase-attribution", "zsh-head-watch"])
        for step in [step for step in named if step.name in named_only]:
            with self.subTest(step=step.name):
                first = step.run.strip().splitlines()[0]
                self.assertTrue(first.startswith(f'[ "${{CI_STEP_NAMED:-}}" = {step.name} ] || '), first)
                self.assertTrue(first.endswith("exit 0; }"), first)
        for step in [step for step in steps if step.name in own_files]:
            with self.subTest(step=step.name):
                self.assertTrue(step.inputs and step.blocks)
                for path in step.inputs:
                    self.assertTrue((ROOT / path).is_file(), path)
                self.assertNotIn("mac_tiers.py", step.run)
        for step in [step for step in steps if step.name in own_inputs]:
            with self.subTest(step=step.name):
                self.assertTrue(step.inputs and step.blocks and step.land_gate)
                for path in step.inputs:
                    if "*" not in path:
                        self.assertTrue((ROOT / path).is_file(), path)
                self.assertNotIn("mac_tiers.py", step.run)
        for step in [step for step in steps if step.name in own_catalog]:
            with self.subTest(step=step.name):
                self.assertTrue(step.inputs and step.blocks)
                for path in step.inputs:
                    if "*" not in path:
                        self.assertTrue((ROOT / path).is_file(), path)
                self.assertNotIn("mac_tiers.py", step.run)
        steps = [step for step in steps if step.name not in own_files | own_inputs | own_catalog]
        canary = table.steps["swift-canary"]
        for step in steps + [canary]:
            with self.subTest(step=step.name):
                tier = {"mac-fast-tier": "fast_tier", "swift-canary": "swift_canary"}[step.name]
                first = step.run.strip().splitlines()[0]
                self.assertTrue(first.startswith(f"python3 -I scripts/ci/mac_tiers.py has {tier} "), first)
                self.assertTrue(first.endswith("|| exit 0"), first)
                self.assertTrue(step.inputs and step.blocks)
        for step in named:
            with self.subTest(named_step=step.name):
                self.assertFalse(step.run.strip().splitlines()[0].startswith("python3 -I scripts/ci/mac_tiers.py has "))
        self.assertTrue(table.steps["mac-fast-tier"].alone)

    def test_the_canary_compiles_on_the_build_fleet_not_a_mac(self) -> None:
        # Leo, 2026-11-25: "stop waiting on ci to get these things in" (the Mac queue was 175 deep).
        canary = ci_steps.load().steps["swift-canary"]
        self.assertEqual(canary.job, "linux")
        self.assertTrue(canary.remote)  # its fleet wait runs beside the other linux steps
        self.assertIn("scripts/ci/fleet_compile_result.py", canary.run)
        self.assertIn("--phase app-debug", canary.run)
        self.assertNotIn("swift build", canary.run)
        self.assertIn("mac_fallback=swift-canary", canary.run)
        self.assertIn("swift-canary", ci_steps.route(ci_steps.load(), [self.ROUTED[0]]).get("linux", []))
        job = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())["jobs"]["mac"]
        self.assertNotIn("swift_canary", json.dumps(job))

    def test_no_fleet_pass_falls_back_to_a_mac(self) -> None:
        # Leo, 2026-11-25: "having our mac fleet be able to like... exist as fallbacks if we messed up logic for
        # linux and whatnot is still fine".
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())
        linux, fb = wf["jobs"]["linux"], wf["jobs"]["mac-fallback"]
        self.assertEqual(linux["outputs"]["mac_fallback"], "${{ steps.run.outputs.mac_fallback }}")
        self.assertEqual(fb["needs"], "linux")
        self.assertEqual(fb["if"], "${{ !cancelled() && needs.linux.outputs.mac_fallback != '' }}")
        self.assertEqual(fb["runs-on"], wf["jobs"]["mac"]["runs-on"])
        run = fb["steps"][-1]["run"]
        self.assertIn('swift build --configuration debug --target "$target"', run)
        self.assertIn("fleet fallback", run)
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "out"
            tools = Path(tmp) / "tools"
            tools.mkdir()
            env = dict(os.environ, GITHUB_OUTPUT=str(out), CI_TOOLS=str(tools))
            env.pop("GITHUB_EVENT_PATH", None)
            script = ci_steps.load().steps["swift-canary"].run.split("fallback() {", 1)[1]
            script = "word=fail\nfallback() {" + script.replace("swift_canary_targets=", "t=")
            (tools / "canary-tiers.txt").write_text("t=CmuxNextCore CmuxNextApp\n")
            subprocess.run(["bash", "-c", script.replace('"$head"', "abc").replace("$head", "abc")],
                           env=env, check=True, capture_output=True)
            self.assertEqual(out.read_text(), "mac_fallback=swift-canary\ncanary_targets=CmuxNextCore CmuxNextApp\n")

    def test_the_inputs_cover_what_the_router_routes(self) -> None:
        t = ci_steps.load()
        for path in self.ROUTED:
            with self.subTest(path=path):
                self.assertIn("mac-fast-tier", ci_steps.route(t, [path]).get("mac", []))
        self.assertEqual(ci_steps.route(t, ["docs/x.md"]).get("mac"), None)

    def test_a_draft_starts_no_mac(self) -> None:
        import pr_router

        callees = {"pr-pipeline.yml": pr_router.load_manifest()["pr-pipeline.yml"]}
        event = {"action": "synchronize", "pull_request": {"draft": True}}
        swift = [self.ROUTED[0]]
        start, why = pr_router.route(event, callees, swift)
        self.assertNotIn("mac-", why["pr-pipeline.yml"])
        self.assertEqual(start, [])
        ready = {"action": "synchronize", "pull_request": {"draft": False}}
        self.assertEqual(pr_router.route(ready, callees, swift)[0], ["pr-pipeline.yml"])

    def test_cmux_next_keeps_them_only_off_the_pull_request(self) -> None:
        jobs = _safe_load_yaml((ROOT / ".github/workflows/cmux-next.yml").read_text())["jobs"]
        for name in ("fast-tier", "fast-tier-fleet"):
            with self.subTest(job=name):
                self.assertNotIn("github.event_name == 'pull_request' && github.base_ref == 'feat-cmux-next'",
                                 jobs[name]["if"])
                self.assertIn("(github.event_name == 'push' && github.ref == 'refs/heads/feat-cmux-next')",
                              jobs[name]["if"])
        for name in ("swift-canary", "swift-canary-fleet"):
            with self.subTest(job=name):
                self.assertIn("&& github.event_name != 'pull_request'", jobs[name]["if"])
                self.assertNotIn("head.repo.full_name == github.repository", jobs[name]["if"])
        placement = jobs["macos-placement"]["steps"]
        text = json.dumps(placement)
        self.assertNotIn("'swift-canary daemon-test generated-files'", text)
        self.assertNotIn("'fast-tier daemon-test generated-files'", text)

    def test_measure_swift_typecheck_and_cmux_vnc_step_migration(self) -> None:
        table = ci_steps.load()
        for name, probe_path in (
            ("measure-swift-typecheck", "scripts/measure/probe.swift"),
            ("cmux-vnc", "Packages/Shared/CmuxVNC/Sources/CmuxVNC/Client.swift"),
        ):
            with self.subTest(step=name):
                step = table.steps[name]
                self.assertEqual(step.job, "mac")
                self.assertIn(name, ci_steps.route(table, [probe_path], pr_scope=True).get("mac", []))
                self.assertNotIn(name, ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("mac", []))
                wf = _safe_load_yaml((ROOT / ".github" / "workflows" / f"{name}.yml").read_text(encoding="utf-8"))
                on = wf.get("on", wf.get(True))
                self.assertIn("feat-cmux-next", on["pull_request"].get("branches-ignore", []))
                self.assertIn("workflow_dispatch", on)


class RepositoryAdvisoryStepsTest(unittest.TestCase):
    """The table's own advisory steps, run as the workflow runs them, against this checkout."""

    def test_they_skip_without_listed_paths_and_never_block(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {
                **os.environ, "RUNNER_TEMP": tmp, "BODY": "x", "TITLE": "docs: a typo", "LABELS": "",
                "PATHS_LISTED": "true", "TREE_LISTED": "true", "ADDITIONS": "1", "DELETIONS": "1",
            }
            env.pop("GITHUB_STEP_SUMMARY", None)
            Path(tmp, "paths.txt").write_text("docs/x.md\n")
            Path(tmp, "status.txt").write_text("M\tdocs/x.md\n")
            Path(tmp, "tree.txt").write_text("docs/x.md\n")
            Path(tmp, "design-surfaces.json").write_text("{}")
            run = subprocess.run(
                [sys.executable, "scripts/ci/ci_steps.py", "run", "--job", "advisory",
                 "--only", "design-spec perf-section cloud-backend"],
                cwd=ROOT, env=env, capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            for name in ("design-spec", "perf-section", "cloud-backend"):
                self.assertIn(f"::group::{name}", run.stdout)
            for name in PR_CHECKS_STEPS:
                self.assertNotIn(f"::group::{name}", run.stdout)
            self.assertNotIn("::error title", run.stdout)

    def test_the_workflow_runs_the_base_table(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-body-checks.yml").read_text())
        body = wf["jobs"]["body"]
        sparse = body["steps"][0]["with"]["sparse-checkout"]
        self.assertIn("ci/steps.toml", sparse)
        self.assertIn("scripts/ci/ci_steps.py", sparse)
        step = next(s for s in body["steps"] if s.get("name") == "Run the advisory steps")
        self.assertIs(step.get("continue-on-error"), True)
        # bash 3.2 (macOS) reads an empty "${only[@]}" under set -u as unbound: the guarded form (cmux#65969).
        self.assertIn('ci_steps.py run --job advisory --label "$LABEL" ${only[@]+"${only[@]}"}', step["run"])
        self.assertIn('only=(--only "capture design-spec perf-section cloud-backend")', step["run"])
        names = [s.get("name", "") for s in body["steps"]]
        for gone in ("Check the description cites each changed surface's spec",
                     "Check the description for a Performance table",
                     "Check where the cloud backend change belongs"):
            self.assertNotIn(gone, names, "the step table runs it")


class PrChecksAdvisoryJobTest(unittest.TestCase):
    """pr-checks.yml's advisory job (CI v2 step 6): its five checks are steps of the table, run from the base."""

    def setUp(self) -> None:
        self.table = ci_steps.load()
        wf = _safe_load_yaml((ROOT / ".github/workflows/pr-checks.yml").read_text())
        self.job = wf["jobs"]["advisory"]
        self.steps = {s.get("name"): s for s in self.job["steps"]}

    def test_its_steps_are_advisory_idle_steps_of_the_table(self) -> None:
        for name in PR_CHECKS_STEPS:
            with self.subTest(step=name):
                step = self.table.steps[name]
                self.assertEqual((step.job, step.blocks, step.klass), ("advisory", False, "idle"))
                self.assertFalse(step.labels, "a label event runs only pr-body-checks.yml's steps")
                self.assertLessEqual(step.timeout, 10 * 60, "within the run step's timeout")

    def test_split_plan_fits_its_fetches_in_its_timeout(self) -> None:
        # The window fetch, its ref fallback, the deepen and its fallback: four bounded fetches, then the checker.
        step = self.table.steps["split-plan"]
        bound = int(re.search(r"fetch\(\) \{ timeout (\d+) ", step.run).group(1))
        self.assertEqual(len(re.findall(r"^\s*(?:\|\| )?fetch ", step.run, re.M)), 4, step.run)
        self.assertGreaterEqual(step.timeout, 4 * bound + 30, "the checker gets the step's last half minute")

    def test_it_runs_the_picked_steps_from_the_base_checkout(self) -> None:
        checkout = self.steps["Check out the advisory steps from the base"]
        # The dispatched run reads the pull request into steps.ev (tests/test_ci_advisory_off_head.py).
        self.assertEqual(checkout["with"]["ref"], "${{ steps.ev.outputs.base_sha }}")
        sparse = checkout["with"]["sparse-checkout"].split()
        for path in ("ci/steps.toml", "scripts/ci/ci_steps.py", "scripts/cmux-next/check-pr-split.py"):
            self.assertIn(path, sparse)
        # Every script a step runs is in the sparse checkout.
        for name in PR_CHECKS_STEPS:
            for path in set(__import__("re").findall(r"scripts/[\w./-]+\.py", self.table.steps[name].run)):
                self.assertIn(path, sparse, f"{name} runs {path}")
        run = self.steps["Run the advisory steps"]
        self.assertIs(run.get("continue-on-error"), True)
        self.assertIn('ci_steps.py run --job advisory --only "$PICKED"', run["run"])
        self.assertIn("::notice::The base branch has no step table", run["run"])
        self.assertEqual(run["if"], "steps.pick.outputs.steps != ''", "an empty --only would run every step")

    def test_split_plan_fetches_two_commits_not_every_branch(self) -> None:
        run = self.table.steps["split-plan"].run
        self.assertNotIn("--unshallow origin\n", run)
        self.assertIn('--shallow-since="14 days ago" origin "$BASE_SHA" "$HEAD_SHA"', run)
        self.assertIn("--no-recurse-submodules", run)
        self.assertIn("--filter=blob:none", run)
        self.assertIn('check-pr-split.py --repo "$repo" --base "$BASE_SHA" --head "$HEAD_SHA" --mode advisory', run)

    def test_split_plan_measures_a_local_pull_request(self) -> None:
        self.measure(old=False)

    def test_split_plan_deepens_when_the_merge_base_is_older_than_its_window(self) -> None:
        self.measure(old=True)

    def test_split_plan_deepens_when_the_window_cut_history_inside_the_pull_request(self) -> None:
        # The head merges a recent commit whose parent is older than the window: the merge base is found inside
        # the window, but the old commit under it is cut off, so commits= would miss it without deepening
        # (review F1 on cmux#49211).
        def git(repo: Path, *args: str, old: bool = False) -> str:
            dated = {"GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z"}
            return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                                  env={**os.environ, **(dated if old else {})}).stdout.strip()

        def commit(repo: Path, name: str, old: bool = False) -> None:
            Path(repo, "webviews", f"{name}.tsx").write_text(f"{name}\n")
            git(repo, "add", "-A")
            git(repo, "commit", "-qm", name, old=old)

        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp, "src")
            Path(src, "webviews").mkdir(parents=True)
            git(src, "init", "-q", "-b", "feat-cmux-next")
            for key, value in (("user.email", "t@example.com"), ("user.name", "t"),
                               ("uploadpack.allowFilter", "true"), ("uploadpack.allowAnySHA1InWant", "true")):
                git(src, "config", key, value)
            commit(src, "root", old=True)
            git(src, "checkout", "-qb", "topic")
            commit(src, "topic-old", old=True)
            commit(src, "topic-new")
            git(src, "checkout", "-q", "feat-cmux-next")
            commit(src, "base-new")
            base = git(src, "rev-parse", "HEAD")
            git(src, "checkout", "-qb", "pr")
            commit(src, "pr-new")
            git(src, "merge", "-q", "--no-edit", "topic")
            head = git(src, "rev-parse", "HEAD")
            whole = subprocess.run([sys.executable, str(ROOT / "scripts/cmux-next/check-pr-split.py"), "--repo",
                                    str(src), "--base", base, "--head", head, "--mode", "advisory"],
                                   cwd=ROOT, capture_output=True, text=True, timeout=120)
            counts = re.search(r"merge-base=\S+ head=\S+ files=\d+ commits=\d+", whole.stdout)
            self.assertIsNotNone(counts, whole.stdout + whole.stderr)
            temp = Path(tmp, "temp")
            temp.mkdir()
            env = {**os.environ, "RUNNER_TEMP": str(temp), "URL": f"file://{src}", "PR": "7",
                   "BASE_SHA": base, "HEAD_SHA": head, "BASE_REF": "feat-cmux-next"}
            run = subprocess.run(["bash", "-euo", "pipefail", "-c", self.table.steps["split-plan"].run],
                                 cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn("history cut inside the pull request", run.stdout)
            self.assertIn(counts.group(0), run.stdout)

    def measure(self, old: bool) -> None:
        def git(repo: Path, *args: str) -> str:
            dated = {"GIT_AUTHOR_DATE": "2000-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2000-01-01T00:00:00Z"}
            return subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, text=True,
                                  env={**os.environ, **(dated if old else {})}).stdout.strip()

        with tempfile.TemporaryDirectory() as tmp:
            src = Path(tmp, "src")
            src.mkdir()
            git(src, "init", "-q", "-b", "feat-cmux-next")
            git(src, "config", "user.email", "t@example.com")
            git(src, "config", "user.name", "t")
            git(src, "config", "uploadpack.allowFilter", "true")
            git(src, "config", "uploadpack.allowAnySHA1InWant", "true")
            Path(src, "a.txt").write_text("a\n")
            git(src, "add", "-A")
            git(src, "commit", "-qm", "base")
            base = git(src, "rev-parse", "HEAD")
            git(src, "checkout", "-qb", "pr")
            Path(src, "webviews").mkdir()
            Path(src, "webviews/b.tsx").write_text("b\n")
            git(src, "add", "-A")
            git(src, "commit", "-qm", "pr")
            head = git(src, "rev-parse", "HEAD")
            temp = Path(tmp, "temp")
            temp.mkdir()
            env = {**os.environ, "RUNNER_TEMP": str(temp), "URL": f"file://{src}", "PR": "7",
                   "BASE_SHA": base, "HEAD_SHA": head, "BASE_REF": "feat-cmux-next"}
            run = subprocess.run(["bash", "-euo", "pipefail", "-c", self.table.steps["split-plan"].run],
                                 cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)
            self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
            self.assertIn(f"merge-base={base} head={head} files=1 commits=1", run.stdout)
            self.assertEqual("No merge base in the last 14 days" in run.stdout, old, run.stdout)

# scripts/ci/ensure-bun.sh: bun VERSION ends up in BIN_DIR, from the PATH, the tool cache or a checked download.
BUN_SCRIPT = ROOT / "scripts/ci/ensure-bun.sh"
BUN_VERSION = "1.4.4"
BUN_OS = {"Darwin": "darwin", "Linux": "linux"}.get(platform.system(), "")
BUN_ARCH = {"arm64": "aarch64", "aarch64": "aarch64", "x86_64": "x64"}.get(platform.machine(), "")


def fake_bun(path: Path, version: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f"#!/bin/sh\necho {version}\n")
    path.chmod(0o755)


@unittest.skipUnless(BUN_OS and BUN_ARCH, "needs macOS or Linux on arm64 or x64")
class EnsureBun(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(subprocess.run, ["rm", "-rf", str(self.tmp)])
        self.cache = self.tmp / "toolcache"
        self.bin = self.tmp / "ci-bin"
        self.path_bin = self.tmp / "path-bin"
        self.path_bin.mkdir()
        self.dist = self.tmp / "dist" / f"bun-v{BUN_VERSION}"
        self.dist.mkdir(parents=True)

    def publish(self, *, corrupt: bool = False, reports: str = BUN_VERSION) -> None:
        name = f"bun-{BUN_OS}-{BUN_ARCH}"
        staged = self.tmp / "staged"
        fake_bun(staged / name / "bun", reports)
        archive = self.dist / f"{name}.zip"
        with zipfile.ZipFile(archive, "w") as z:
            z.write(staged / name / "bun", f"{name}/bun")
        digest = "0" * 64 if corrupt else hashlib.sha256(archive.read_bytes()).hexdigest()
        (self.dist / "SHASUMS256.txt").write_text(f"{'f' * 64}  other.zip\n{digest}  {name}.zip\n")

    def run_script(self) -> subprocess.CompletedProcess[str]:
        env = git_fixture_env.fixture_env({"PATH": f"{self.path_bin}:/usr/bin:/bin", "HOME": str(self.tmp),
                                           "RUNNER_TOOL_CACHE": str(self.cache),
                                           "ENSURE_BUN_DIST": (self.tmp / "dist").as_uri()})
        return subprocess.run(["bash", str(BUN_SCRIPT), BUN_VERSION, str(self.bin)], env=env, text=True,
                              capture_output=True, timeout=60)

    def test_the_pinned_bun_on_path_is_linked_and_nothing_is_downloaded(self) -> None:
        fake_bun(self.path_bin / "bun", BUN_VERSION)
        done = self.run_script()  # no dist published: a download would fail
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(Path(self.bin / "bun").resolve(), (self.path_bin / "bun").resolve())

    def test_any_other_bun_on_path_is_not_taken(self) -> None:
        # The workflows pinned 1.4.4 exactly: a newer bun a shared host has must not decide frozen installs.
        self.publish()
        for have in ("1.4.5", "1.10.0", "1.4.3", "1.3.14", "2.0.0", "1.4.4-rc.1", "garbage"):
            with self.subTest(have=have):
                fake_bun(self.path_bin / "bun", have)
                done = self.run_script()
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertIn(f"bun {BUN_VERSION} from", done.stdout)
                self.assertEqual(subprocess.run([self.bin / "bun", "--version"], text=True,
                                                capture_output=True).stdout.strip(), BUN_VERSION)

    def test_a_download_is_checked_unpacked_and_kept_in_the_tool_cache(self) -> None:
        self.publish()
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertTrue((self.cache / "bun" / BUN_VERSION / BUN_ARCH / "bun").is_file())
        (self.dist / "SHASUMS256.txt").unlink()  # the second run finds it cached: no network
        done = self.run_script()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("from " + str(self.cache), done.stdout)

    def test_bunx_is_beside_bun_whichever_way_bun_came(self) -> None:
        # setup-bun gave steps `bunx` too; web's playwright webServer runs `bunx next` (#53426: "bunx: not found").
        ways = {"path": lambda: fake_bun(self.path_bin / "bun", BUN_VERSION), "download": self.publish, "cache": lambda: None}
        for way, arrange in ways.items():
            with self.subTest(way=way):
                arrange()
                done = self.run_script()
                self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
                self.assertEqual(os.readlink(self.bin / "bunx"), "bun")
                self.assertEqual((self.bin / "bunx").resolve(), (self.bin / "bun").resolve())
                (self.bin / "bunx").unlink()
                if way == "path":
                    (self.path_bin / "bun").unlink()

    def test_a_download_that_does_not_match_its_checksum_fails(self) -> None:
        self.publish(corrupt=True)
        done = self.run_script()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("does not match SHASUMS256.txt", done.stdout + done.stderr)
        self.assertFalse((self.bin / "bun").exists())

    def test_a_download_that_reports_another_version_fails(self) -> None:
        self.publish(reports="1.4.3")
        done = self.run_script()
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("not " + BUN_VERSION, done.stdout + done.stderr)




class BunInstallLockTest(unittest.TestCase):
    def test_every_bun_install_holds_the_job_lock(self) -> None:
        # Parallel steps share bun's global cache; two installs at once failed copying from it (ENOENT).
        for name, step in ci_steps.load().steps.items():
            for line in step.run.splitlines():
                if line.lstrip().startswith("#"):
                    continue
                if re.search(r"\bbun (install|i)\b", line):
                    with self.subTest(step=name, line=line.strip()):
                        self.assertIn('flock "$CI_TOOLS/bun-install.lock" bun install', line)
                # The bounded wrapper runs `bun install` too; unlocked, web-complexity's install raced
                # web-typecheck's in the same web/node_modules (#55938).
                if "bun-install.sh" in line:
                    with self.subTest(step=name, line=line.strip()):
                        self.assertIn('flock "$CI_TOOLS/bun-install.lock" bash ', line)


class WebBrowserStepsTest(unittest.TestCase):
    """The web-browser job's steps: ci-web.yml's browser jobs on a feat-cmux-next pull request, routed by their
    web subarea (web_subareas.py), which their globs cover and their first line narrows."""

    STEPS = {"web-instant-navigation": "instant", "agent-pane-real-acpmux": "agent_pane"}

    def test_their_globs_cover_the_subarea(self) -> None:
        import web_subareas

        steps = ci_steps.load().steps
        samples = {
            "instant": sorted(web_subareas.INSTANT_EXACT) + [p + "x.ts" for p in web_subareas.INSTANT_PREFIXES],
            "agent_pane": sorted(web_subareas.AGENT_PANE_EXACT) + sorted(web_subareas.REACT_EXACT)
            + [p + "x.ts" for p in web_subareas.AGENT_PANE_PREFIXES + web_subareas.REACT_PREFIXES]
            + ["schemas/settings/x.json", "release-notes/next/highlights/x.md", "web/data/model-catalog/snapshot.json"],
        }
        # chat_flow is agent_pane less the acpmux build (web_subareas.classify_paths); the loop skips what it leaves out.
        samples["chat_flow"] = samples["agent_pane"] + [p + "x.sh" for p in web_subareas.CHAT_FLOW_PREFIXES]
        # chat-flow-shift-budget is not a ci-web.yml job, but its globs cover its subarea the same way.
        for name, subarea in {**self.STEPS, "chat-flow-shift-budget": "chat_flow"}.items():
            self.assertEqual(steps[name].job, "web-browser")
            for path in samples[subarea] + sorted(web_subareas.ALL_SUBAREA_INPUTS):
                if not getattr(web_subareas.classify_paths([path], ROOT), subarea):
                    continue
                with self.subTest(step=name, path=path):
                    self.assertTrue(ci_steps.routed(steps[name], [path]))
            self.assertTrue(steps[name].run.lstrip().startswith(f"python3 -I scripts/ci/web_subareas.py has {subarea} || exit 0"))

    def test_has_answers_from_the_listed_paths(self) -> None:
        # In process, through main(), as the step's `python3 -I scripts/ci/web_subareas.py has ...` line calls it.
        # A subprocess per call derived web-bundle-key.py's inputs again each time (git ls-files, a promisor blob
        # fetch in a blobless checkout) and one ran past its 60 s on a loaded runner (job 153132454480); here the
        # lru_cache'd derivation is made once and shared with the other tests in this class.
        import web_subareas

        def has(subarea, paths):
            env = {k: v for k, v in os.environ.items() if k != "CI_PATHS_FILE"}
            with tempfile.NamedTemporaryFile("w", suffix=".txt", delete=False) as f:
                f.write("".join(p + "\n" for p in paths or []))
            if paths is not None:
                env["CI_PATHS_FILE"] = f.name
            cwd = os.getcwd()
            try:
                os.chdir(ROOT)
                with mock.patch.dict(os.environ, env, clear=True), \
                        mock.patch.object(sys, "argv", ["web_subareas.py", "has", subarea]), \
                        contextlib.redirect_stdout(io.StringIO()):
                    try:
                        return web_subareas.main()
                    except SystemExit as stop:
                        return stop.code if isinstance(stop.code, int) else 1
            finally:
                os.chdir(cwd)
                os.unlink(f.name)

        self.assertEqual(has("instant", ["web/app/page.tsx"]), 0)
        self.assertEqual(has("instant", ["webviews/src/a.ts"]), 1)
        self.assertEqual(has("agent_pane", ["cmux-tui/crates/acpmux/src/lib.rs"]), 0)
        # A standalone webview test other than the two is not the pane's input.
        self.assertEqual(has("agent_pane", ["webviews/test/other.test.ts"]), 1)
        self.assertEqual(has("agent_pane", None), 0)
        self.assertEqual(has("agent_pane", []), 0)
        self.assertNotEqual(has("no_such", ["web/a.ts"]), 0)

    def test_the_real_daemon_lane_routes_on_acpmux_build_inputs_only(self) -> None:
        """agent-pane-real-acpmux builds acpmux: a crate outside its build skips it, and chat-flow-shift-budget (the
        stand-in daemon, no Rust build) skips every cmux-tui/ change."""
        import web_subareas

        built = web_subareas.acpmux_build_crates(str(ROOT))
        self.assertIsNotNone(built)
        self.assertLessEqual({"acpmux", "acpmux-core", "cmux-browser-host"}, built)
        crates = sorted(p.name for p in (ROOT / "cmux-tui" / "crates").iterdir() if (p / "Cargo.toml").is_file())
        outside = [name for name in crates if name not in built]
        self.assertTrue(outside, "some workspace crate is outside acpmux's build")
        for path, pane in [
            ("cmux-tui/crates/acpmux/src/lib.rs", True),
            ("cmux-tui/crates/acpmux-core/src/lib.rs", True),
            ("cmux-tui/crates/cmux-browser-host/js/guide.md", True),
            ("cmux-tui/Cargo.lock", True),
            ("cmux-tui/crates/no-such-crate-yet/src/lib.rs", True),
            (f"cmux-tui/crates/{outside[0]}/src/lib.rs", False),
        ]:
            with self.subTest(path=path):
                areas = web_subareas.classify_paths([path], ROOT)
                self.assertEqual(areas.agent_pane, pane)
                self.assertFalse(areas.chat_flow)
        areas = web_subareas.classify_paths(["webviews/src/a.ts"], ROOT)
        self.assertTrue(areas.agent_pane and areas.chat_flow)
        steps = ci_steps.load().steps
        self.assertTrue(steps["chat-flow-shift-budget"].run.lstrip().startswith(
            "python3 -I scripts/ci/web_subareas.py has chat_flow || exit 0"))
        self.assertFalse(ci_steps.routed(steps["chat-flow-shift-budget"], ["cmux-tui/crates/acpmux/src/lib.rs"]))

    def test_ci_web_skips_them_only_on_a_feat_cmux_next_pull_request(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/ci-web.yml").read_text())
        for name in self.STEPS:
            with self.subTest(job=name):
                self.assertTrue(wf["jobs"][name]["if"].endswith(
                    "&& (github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next') }}"))
        status = wf["jobs"]["web-status"]["steps"][0]["run"]
        self.assertIn('may_skip.update({"web-typecheck", "web-tests", "web-production-build", "web-instant-navigation", '
                      '"agent-pane-real-acpmux"})', status)


class RustToolCompileCacheTest(unittest.TestCase):
    """The rust tool's cargo compiles through the runner's own sccache on a persistent GHA pool runner (its
    SCCACHE_DIR outlives the job; the job-done hook wipes target/, so with no wrapper every cmux_next_ daemon test
    run compiled 626 crates cold), keeps a wrapper already set (the fleet's kache), keeps a wrapper its caller sets on
    cargo (cargo-giant-lock.sh, with sccache inside it), and changes nothing elsewhere."""

    def run_tool(self, call_env: dict[str, str] | None = None, **env: str) -> tuple[str, str]:
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            cargo_home, tools, stub_bin, cache = base / "cargo", base / "tools", base / "stub", base / "sccache"
            for d in (cargo_home / "bin", tools, stub_bin, cache):
                d.mkdir(parents=True)
            (cargo_home / "bin" / "rustup").write_text("#!/bin/sh\nexit 0\n")
            (cargo_home / "bin" / "cargo").write_text('#!/bin/sh\necho "wrapper=${RUSTC_WRAPPER:-none} inner=${CARGO_GROUPS_INNER_WRAPPER:-none} args=$*"\n')
            (stub_bin / "sccache").write_text("#!/bin/sh\nexit 0\n")
            for f in (cargo_home / "bin" / "rustup", cargo_home / "bin" / "cargo", stub_bin / "sccache"):
                f.chmod(0o755)
            full = {"PATH": f"{stub_bin}:/usr/bin:/bin", "HOME": tmp, "CARGO_HOME": str(cargo_home),
                    "CI_TOOLS": str(tools), "GITHUB_ACTIONS": "true", "SCCACHE_DIR": str(cache)}
            full.update(env)
            full = {k: v for k, v in full.items() if v != ""}
            subprocess.run(["bash", "-euo", "pipefail", "-c", ci_steps.load().tools["rust"]], env=full, check=True,
                           capture_output=True, text=True, cwd=ROOT)
            said = subprocess.run([str(tools / "bin" / "cargo"), "test", "-p", "x"], env={**full, **(call_env or {})},
                                  check=True,
                                  capture_output=True, text=True).stdout.strip()
            return said, str(stub_bin / "sccache")

    def test_a_pool_runner_with_sccache_compiles_through_it(self) -> None:
        said, sccache = self.run_tool()
        self.assertEqual(said, f"wrapper={sccache} inner=none args=test -p x")

    def test_a_wrapper_already_set_is_kept(self) -> None:
        said, _ = self.run_tool(RUSTC_WRAPPER="/opt/kache/kache")
        self.assertEqual(said, "wrapper=/opt/kache/kache inner=none args=test -p x")

    def test_no_sccache_dir_or_not_actions_is_as_before(self) -> None:
        for env in ({"SCCACHE_DIR": ""}, {"GITHUB_ACTIONS": ""}):
            with self.subTest(env=env):
                said, _ = self.run_tool(**env)
                self.assertEqual(said, "wrapper=none inner=none args=test -p x")

    def test_a_callers_giant_lock_is_kept_with_sccache_inside(self) -> None:
        # cmux-next-member-tests.sh and cargo-groups.sh set RUSTC_WRAPPER to the giant lock before running cargo; the
        # shim used to overwrite it with sccache, dropping the lock.
        lock = "/repo/scripts/ci/cargo-giant-lock.sh"
        said, sccache = self.run_tool(call_env={"RUSTC_WRAPPER": lock})
        self.assertEqual(said, f"wrapper={lock} inner={sccache} args=test -p x")


class IosJobTest(unittest.TestCase):
    """The `ios` job: cmux-next-ios-kit.yml's kit tests and ios-reliability-matrix.yml's protocol and phone legs on a
    feat-cmux-next pull request, folded into the table (CI v2 step 11). Leo, 2026-11-24: "how about finishing up
    our borg/ci v2? did we finish all 27+ things?"
    """

    def wf(self) -> dict:
        return _safe_load_yaml((ROOT / ".github/workflows/pr-pipeline.yml").read_text())

    def test_it_runs_on_a_controller_grant_and_a_fork_on_a_github_hosted_runner(self) -> None:
        jobs = self.wf()["jobs"]
        self.assertEqual(jobs["ios-macos"]["runs-on"], jobs["mac"]["runs-on"])
        self.assertNotIn("ios-runner", jobs)
        self.assertNotIn("needs", jobs["ios"])
        self.assertEqual(
            jobs["ios"]["runs-on"],
            "${{ github.repository_owner != 'manaflow-ai' && 'macos-26' || github.event_name == 'pull_request' && "
            "github.event.pull_request.head.repo.full_name != github.repository && 'macos-26' || "
            "fromJSON(format('[\"cmux-{0}-{1}-mac\",\"cmux-sim-1\",\"cmux-size-6c\",\"cmux-mem-16g\"]', github.run_id, github.run_attempt)) }}")
        # The fast verdict still has its picker (tests/test_ci_ios_fast_verdict.py).
        self.assertIn("needs.ios-fast-runner.outputs.runs_on", jobs["ios-fast"]["runs-on"])
        steps = jobs["ios-fast-runner"]["steps"]
        pick = next(s for s in steps if s.get("id") == "pool")
        self.assertIn('--lane pipeline', pick["run"])
        self.assertIn('--order "$POOL_ORDER"', pick["run"])
        self.assertEqual(pick["env"]["POOL_ORDER"], "${{ vars.CI_PR_POOL_ORDER }}")
        sparse = steps[0]["with"]["sparse-checkout"].splitlines()
        self.assertTrue("scripts/ci/xcode-pins.txt" in sparse or "scripts/ci/" in sparse)
        names = [s.get("name") for s in jobs["ios"]["steps"]]
        # owned_pool_rescue.py reads "Select Xcode"; it comes before the steps that need Xcode.
        self.assertLess(names.index("Select Xcode"), names.index("Run the routed ios steps (ci/steps.toml)"))

    def test_the_pipeline_lane_is_not_sim_first(self) -> None:
        import ios_runner_pool

        self.assertIn("pipeline", ios_runner_pool.LANES)
        self.assertNotIn("pr-router.yml", getattr(ios_runner_pool, "IOS_WORKFLOWS", ()))

    def test_each_mac_step_runs_alone(self) -> None:
        steps = {s.name: s for s in ci_steps.load().steps.values() if s.job == "ios"}
        self.assertEqual(sorted(steps), ["ios-kit", "ios-kit-macos", "ios-phone-cells"])
        for step in steps.values():
            with self.subTest(step=step.name):
                self.assertTrue(step.alone)
                self.assertIn("rust", step.needs)
        self.assertTrue(ci_steps.load().steps["ios-matrix-protocol"].alone)

    def test_markdown_and_verify_paths_take_no_mac(self) -> None:
        t = ci_steps.load()
        self.assertNotIn("ios", ci_steps.route(t, ["cmux-next-ios/README.md"]))
        self.assertNotIn("ios", ci_steps.route(t, ["cmux-next-ios/verify/x.swift"]))
        self.assertEqual(ci_steps.route(t, ["cmux-next-ios/CmuxMobileKit/Sources/CmuxMobileModel/Resources/notes.md"])
                         .get("ios"), ["ios-kit-macos", "ios-kit"])
        self.assertEqual(ci_steps.route(t, ["cmux-next-ios/CmuxKit/Sources/CmuxKit/A.swift"]).get("ios"),
                         ["ios-kit-macos", "ios-kit"])

    def test_roaming_routes_its_cargo_closure(self) -> None:
        from unittest.mock import patch
        import ios_link_ffi_key

        # The integration target builds dev dependencies too. Reuse the build-key
        # walker so new path dependencies or vendored patches cannot silently skip it.
        with patch.object(ios_link_ffi_key, "FFI", "cmux-next-ios/rust/crates/cmux-mobile-link"), \
                patch.object(ios_link_ffi_key, "BUILT_TABLES",
                             ("dependencies", "build-dependencies", "dev-dependencies")):
            packages, roots = ios_link_ffi_key.closure("HEAD")
        paths = [f"{pkg}/{leaf}" for pkg in packages for leaf in ("Cargo.toml", "src/lib.rs")]
        paths += [f"{root}/{name}" for root in roots for name in ("Cargo.toml", "Cargo.lock")]
        paths += ["cmux-tui/.cargo/config.toml", "cmux-next-ios/rust/.cargo/config.toml"]
        table = ci_steps.load()
        for path in paths:
            with self.subTest(path=path):
                self.assertIn("ios-roaming-headless", ci_steps.route(table, [path], pr_scope=True).get("linux", []))
        self.assertNotIn("ios-roaming-headless", ci_steps.route(table, ["webviews/README.md"], pr_scope=True).get("linux", []))

    def test_the_macos_swift_test_runs_beside_the_simulator_leg(self) -> None:
        # Goal ios-ci-under-5min: the kit's macOS swift test ran before the simulator leg in one step on one Mac;
        # now it is ios-kit-macos, which the `ios macos` job runs beside the `ios` job, and ios is the longer leg.
        steps = ci_steps.load().steps
        kit, macos = steps["ios-kit"], steps["ios-kit-macos"]
        self.assertIn("swift test --package-path cmux-next-ios/CmuxMobileKit", macos.run)
        self.assertNotIn("swift test --package-path", kit.run)
        self.assertIn("xcodebuild test", kit.run)
        self.assertNotIn("xcodebuild", macos.run)
        for step in (kit, macos):
            with self.subTest(step=step.name):
                self.assertIn("bash scripts/ci/ios_link_ffi.sh 8", step.run)
                self.assertIn("git diff --exit-code -- cmux-next-ios/", step.run)
                # The run text names no event variable, so a pass is still reused.
                self.assertFalse([v for v in ci_steps.EVENT_VARS if v in step.run])
        # The same inputs (bar the simulator leg's own helpers and the pool phone's script), so the macOS leg routes exactly when the simulator leg does; ios-kit also reads the
        # macOS leg's verdict through the helper, and runs its measured tests alone after the rest (T43).
        self.assertEqual(set(kit.inputs) - set(macos.inputs), {"scripts/ci/ios_macos_leg.py", "scripts/ci/github_refusal.py",
                                                               "scripts/ci/ios-sim-linux-test.sh", "scripts/ci/ios_kit_measured_alone.py"})
        self.assertEqual(set(macos.inputs) - set(kit.inputs), {"scripts/ci/hung_test_watchdog.py"})
        self.assertEqual(kit.ignore, macos.ignore)
        # The ordering rule both legs had in one step: a red macOS leg skips the simulator and fails ios-kit.
        self.assertEqual(kit.run.count("python3 -I scripts/ci/ios_macos_leg.py state"), 2)
        self.assertLess(kit.run.index("ios_macos_leg.py state"), kit.run.index("xcodebuild test"))
        jobs = self.wf()["jobs"]
        leg = jobs["ios-macos"]
        self.assertEqual(leg["name"], "ios macos")
        self.assertNotIn("needs", leg)
        self.assertEqual(jobs["ios"]["permissions"]["actions"], "read")
        ios_run = next(s for s in jobs["ios"]["steps"] if s.get("name") == "Run the routed ios steps (ci/steps.toml)")
        self.assertEqual(ios_run["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertIn('if n != "ios-kit-macos"', ios_run["run"])
        self.assertIn('--only "$only"', ios_run["run"])

    def test_the_ios_jobs_only_list_leaves_the_macos_leg_out(self) -> None:
        jobs = self.wf()["jobs"]
        run = next(s["run"] for s in jobs["ios"]["steps"] if s.get("name") == "Run the routed ios steps (ci/steps.toml)")
        pick = run.split("python3 -I -c '", 1)[1].split("')\"", 1)[0]
        for routed, want in ((["ios-kit-macos", "ios-kit", "ios-phone-cells"], "ios-kit ios-phone-cells"),
                             (["ios-phone-cells"], "ios-phone-cells"), (["ios-kit-macos"], "none"), ([], "none")):
            with self.subTest(routed=routed):
                got = subprocess.run([sys.executable, "-I", "-c", pick], input=json.dumps({"ios": routed}),
                                     capture_output=True, text=True, check=True).stdout.strip()
                self.assertEqual(got, want)

    def test_the_old_workflows_keep_only_the_nightly_and_the_dispatch(self) -> None:
        # The pull request runs their checks as table steps, and so does the post-merge batch (suites
        # pr-pipeline-ios and pr-pipeline-linux): only the nightly cron and a dispatch start them. The kit's push
        # names its own file alone, which registers it so a dispatch does not answer 404.
        for name, kept in (("cmux-next-ios-kit.yml", {"push", "workflow_dispatch"}),
                           ("ios-reliability-matrix.yml", {"workflow_dispatch", "schedule"})):
            with self.subTest(workflow=name):
                on = _safe_load_yaml((ROOT / ".github/workflows" / name).read_text())[True]
                self.assertEqual(kept, set(on))
                if "push" in on:
                    self.assertEqual(on["push"]["paths"], [f".github/workflows/{name}"])


class IosMacosLegTest(unittest.TestCase):
    """scripts/ci/ios_macos_leg.py: the `ios macos` job's verdict so far, which ios-kit reads before and after its
    simulator leg; an unread one runs the simulator, as a green one does."""

    ENV = {"GITHUB_RUN_ID": "7", "GITHUB_RUN_ATTEMPT": "2", "GITHUB_REPOSITORY": "o/r", "GH_TOKEN": "t"}

    def state(self, jobs, env=None) -> tuple[str, list[str]]:
        import ios_macos_leg

        asked: list[str] = []

        def read(path: str) -> dict:
            asked.append(path)
            if isinstance(jobs, Exception):
                raise jobs
            return {"jobs": jobs}
        return ios_macos_leg.state(dict(self.ENV if env is None else env), read), asked

    def test_it_reads_the_leg_of_this_run_attempt(self) -> None:
        def job(status, conclusion=None, name="pr pipeline / ios macos"):
            return {"name": name, "status": status, "conclusion": conclusion}
        other = job("completed", "failure", "pr pipeline / ios")
        cases = (([other, job("completed", "failure")], "failure"), ([job("completed", "timed_out")], "failure"),
                 ([job("completed", "cancelled")], "failure"), ([job("completed", "success")], "success"),
                 ([job("completed", "skipped")], "unknown"), ([job("in_progress")], "pending"),
                 ([job("queued", name="ios macos")], "pending"), ([other], "unknown"), ([], "unknown"))
        for jobs, want in cases:
            with self.subTest(jobs=jobs):
                got, asked = self.state(jobs)
                self.assertEqual(got, want)
                self.assertEqual(asked[0], "/repos/o/r/actions/runs/7/attempts/2/jobs?per_page=100&page=1")

    def test_it_fails_open(self) -> None:
        # The fake refusal's "ios macos leg: unread (HTTP 403)" stays out of the job log: uncaptured, it read as a live
        # 403 in base run 46224109531's linux leg (11-29), where ios-kit made no REST read at all.
        import contextlib
        import io

        with contextlib.redirect_stderr(io.StringIO()) as err:
            self.assertEqual(self.state(RuntimeError("HTTP 403"))[0], "unknown")
        self.assertIn("ios macos leg: unread (HTTP 403)", err.getvalue())
        self.assertEqual(self.state([], {k: v for k, v in self.ENV.items() if k != "GITHUB_RUN_ID"}), ("unknown", []))
        import ios_macos_leg

        self.assertEqual(ios_macos_leg.state({k: v for k, v in self.ENV.items() if k != "GH_TOKEN"}), "unknown")

    def test_a_refusal_names_why(self) -> None:
        # A bare "HTTP 403" told a spent token bucket, a secondary limit and an allow-list refusal apart by nothing.
        import deadline_http
        import ios_macos_leg

        headers = deadline_http.Headers({"x-ratelimit-remaining": "0", "x-ratelimit-resource": "core"})
        got = ios_macos_leg.refusal(b'{"message": "API rate limit exceeded for installation ID 9"}', headers)
        self.assertEqual(got, "message='API rate limit exceeded for installation ID 9'; X-RateLimit-Remaining=0; "
                              "X-RateLimit-Resource=core")
        self.assertEqual(ios_macos_leg.refusal(b"<html>", deadline_http.Headers()), "message='<html>'")

    def test_it_turns_the_pages_until_it_finds_the_leg(self) -> None:
        import ios_macos_leg

        pages = {1: [{"name": f"j{i}", "status": "completed", "conclusion": "success"} for i in range(100)],
                 2: [{"name": "pr pipeline / ios macos", "status": "completed", "conclusion": "failure"}]}
        asked: list[str] = []

        def read(path: str) -> dict:
            asked.append(path)
            return {"jobs": pages.get(int(path.rsplit("=", 1)[1]), [])}
        self.assertEqual(ios_macos_leg.state(dict(self.ENV), read), "failure")
        self.assertEqual(len(asked), 2)

    def test_the_cli_prints_one_word_and_exits_zero(self) -> None:
        env = {k: v for k, v in os.environ.items() if k not in ("GH_TOKEN", "GITHUB_TOKEN")}
        got = subprocess.run([sys.executable, "-I", str(ROOT / "scripts/ci/ios_macos_leg.py"), "state"], env=env,
                             capture_output=True, text=True)
        self.assertEqual((got.returncode, got.stdout), (0, "unknown\n"))


class CrateStore:
    def __init__(self, hits: dict[str, str] | None = None) -> None:
        self.hits = hits or {}  # step name -> key that passed
        self.asked: list[tuple[str, str, bool]] = []
        self.posted: list[tuple[str, str, str, bool]] = []
        self.error = ""

    def lookup(self, key: str, step: str, audit: bool = False) -> dict | None:
        self.asked.append((key, step, audit))
        return {"key": key, "run_url": "r"} if self.hits.get(step) == key else None

    def post(self, key: str, step: str, outcome: str, seconds: float, audit: bool = False) -> None:
        self.posted.append((key, step, outcome, audit))


class CrateResults(unittest.TestCase):
    """scripts/ci/crate_results.py: cmux-next-daemon-tests keyed per crate (its files, its path dependencies', what
    its sources name outside it), so a change to one crate reruns only the crates that reach it."""

    TREE = {
        "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["crates/a", "crates/b", "crates/c"]\n'
                               '[workspace.dependencies]\nc = { path = "crates/c" }\n',
        "cmux-tui/Cargo.lock": "# lock\n",
        "cmux-tui/crates/a/Cargo.toml": '[package]\nname = "a"\n',
        "cmux-tui/crates/a/src/lib.rs": 'const X: &str = include_str!("../../../../shared/x.txt");\n'
                                        'fn p() { let _ = std::path::Path::new("..").join("crates"); }\n',
        "cmux-tui/crates/a/tests/ta.rs": "#[test] fn cmux_next_a() {}\n",
        "cmux-tui/crates/b/Cargo.toml": '[package]\nname = "b"\n[dev-dependencies]\nc = { workspace = true }\n',
        "cmux-tui/crates/b/src/lib.rs": "pub fn b() {}\n",
        "cmux-tui/crates/b/tests/tb.rs": "#[test] fn cmux_next_b() {}\n",
        "cmux-tui/crates/c/Cargo.toml": '[package]\nname = "c"\n',
        "cmux-tui/crates/c/src/lib.rs": "pub fn c() {}\n",
        "shared/x.txt": "x\n",
        "other/y.txt": "y\n",
    }
    ARGS = ["-p", "a", "-p", "b", "--lib", "--test", "ta", "--test", "tb"]

    def setUp(self):
        # ci_steps.audited runs AUDIT_PERCENT of hits anyway, rolled on the key. A crate key carries ci/steps.toml's
        # step fields, so an unrelated edit there moves it, and one key in twenty lands in the audit and runs. The
        # reuse tests pin no audit; test_an_audited_hit_runs_and_posts_as_an_audit patches its own on top.
        patcher = mock.patch.object(crate_results.ci_steps, "audited", lambda key, env: False)
        patcher.start()
        self.addCleanup(patcher.stop)

    _TEMPLATE: Path | None = None

    @classmethod
    def _ensure_template(cls) -> Path:
        if cls._TEMPLATE is not None and cls._TEMPLATE.exists():
            return cls._TEMPLATE
        root = Path(tempfile.mkdtemp(prefix="crate-results-tmpl-"))
        owner_pid = os.getpid()
        atexit.register(lambda d=str(root), p=owner_pid: shutil.rmtree(d, ignore_errors=True) if os.getpid() == p else None)
        for path, text in cls.TREE.items():
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(text)
        subprocess.run(["git", "init", "-q"], cwd=root, check=True)
        subprocess.run(["git", "add", "-A"], cwd=root, check=True)
        subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
                        "commit", "-qm", "t"], cwd=root, check=True)
        cls._TEMPLATE = root
        return root

    def repo(self, changes: dict[str, str] | None = None) -> Path:
        parent = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, parent, True)
        root = parent / "repo"
        shutil.copytree(self._ensure_template(), root)
        if changes:
            for path, text in changes.items():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).write_text(text)
            subprocess.run(["git", "add", "-A"], cwd=root, check=True)
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false",
                            "commit", "-qm", "c"], cwd=root, check=True)
        return root

    def keys(self, changes: dict[str, str] | None = None) -> dict[str, str]:
        root = self.repo(changes)
        ws = crate_results.Workspace(crate_results.tree_files(root), crate_results.disk_reader(root))
        return {n: crate_results.crate_key(ws, f, n, fl, ts, crate_results.step_doc({})) for n, f, fl, ts in crate_results.crates(ws, self.ARGS)}

    def test_a_crate_key_moves_with_its_files_its_path_deps_and_what_it_names_outside_it(self):
        base = self.keys()
        dep = self.keys({"cmux-tui/crates/c/src/lib.rs": "pub fn c() { 1; }\n"})
        self.assertEqual(dep["a"], base["a"], "a does not reach c")
        self.assertNotEqual(dep["b"], base["b"], "b reaches c through a workspace dev-dependency")
        named = self.keys({"shared/x.txt": "changed\n"})
        self.assertNotEqual(named["a"], base["a"], "a's include_str! names shared/x.txt")
        self.assertEqual(named["b"], base["b"])
        self.assertEqual(self.keys({"other/y.txt": "z\n"}), base, "a file no crate reads moves no key")
        self.assertNotEqual(self.keys({"cmux-tui/Cargo.lock": "# other\n"})["a"], base["a"], "the lock moves all")

    def test_crate_step_names_are_ones_the_store_takes(self):
        # build-fleet/cmd/controller/step_results.go stepResultStepRE: a name outside it is refused, every lookup misses.
        store = CrateStore()
        self.plan(store)
        self.assertTrue(store.asked)
        for _key, step, _audit in store.asked:
            self.assertRegex(step, r"^[A-Za-z0-9._-]{1,80}$")

    def test_a_climb_to_a_folder_around_the_crate_names_nothing(self):
        root = self.repo()
        ws = crate_results.Workspace(crate_results.tree_files(root), crate_results.disk_reader(root))
        self.assertNotIn("cmux-tui/crates/b/src/lib.rs", ws.inputs("cmux-tui/crates/a"))

    def plan(self, store, args=None, env=None):
        root = self.repo()
        state = root / "state.json"
        out = io.StringIO()
        runs = crate_results.plan(state, list(args or self.ARGS), env or {}, root=root, store=store, out=out)
        return runs, state, out.getvalue()

    def test_a_crate_whose_key_passed_before_does_not_run(self):
        keys = self.keys()
        # The ordinary cache-hit contract is independent of the production audit sample.
        with mock.patch.object(crate_results.ci_steps, "audited", return_value=False):
            runs, state, out = self.plan(CrateStore({"crate.a": keys["a"]}))
        self.assertEqual(runs, ["-p", "b", "--lib", "--test", "tb"])
        self.assertIn("a reused", out)
        store = CrateStore()
        crate_results.post(state, {}, store=store)
        self.assertEqual([(k, s) for k, s, *_ in store.posted], [(keys["b"], "crate.b")])

    def test_every_crate_reused_runs_nothing(self):
        keys = self.keys()
        # The ordinary cache-hit contract is independent of the production audit sample.
        with mock.patch.object(crate_results.ci_steps, "audited", return_value=False):
            runs, state, _ = self.plan(CrateStore({"crate.a": keys["a"], "crate.b": keys["b"]}))
        self.assertEqual(runs, [])
        store = CrateStore()
        crate_results.post(state, {}, store=store)
        self.assertEqual(store.posted, [])

    def test_an_audited_hit_runs_and_posts_as_an_audit(self):
        keys = self.keys()
        with mock.patch.object(crate_results.ci_steps, "audited", lambda key, env: key == keys["a"]):
            runs, state, out = self.plan(CrateStore({"crate.a": keys["a"]}))
        self.assertIn("-p", runs)
        self.assertIn("a", runs)
        store = CrateStore()
        crate_results.post(state, {}, store=store)
        self.assertIn((keys["a"], "crate.a", "pass", True), store.posted)

    def test_daemon_tests_step_aligns_acpmux_shard_profile_and_giant_lock(self):
        step = ci_steps.load().steps["cmux-next-daemon-tests"]
        self.assertIn("scripts/ci/acpmux-test-shards.py", step.inputs)
        self.assertIn("scripts/ci/cargo-giant-lock.sh", step.inputs)
        self.assertIn("acpmux-test-shards.py cmux_next_", step.run)
        self.assertIn("profile.dev.package.acpmux.debug=", step.run)
        self.assertIn("profile.dev.package.acpmux.codegen-units=", step.run)
        self.assertIn("scripts/ci/cargo-giant-lock.sh", step.run)

    def test_what_it_cannot_split_or_ask_runs_every_crate(self):
        self.assertEqual(self.plan(CrateStore(), ["--workspace"])[0], ["--workspace"])
        self.assertEqual(self.plan(CrateStore(), ["-p", "nope"])[0], ["-p", "nope"])
        self.assertEqual(self.plan(CrateStore(), ["-p", "a", "--test", "nope"])[0], ["-p", "a", "--test", "nope"])
        with mock.patch.object(crate_results.ci_steps.StepResults, "from_env", return_value=None):
            runs, _state, out = self.plan(None)
        self.assertEqual(runs, self.ARGS)
        self.assertIn("no store", out)

    def test_a_broken_plan_runs_every_crate_and_only_reused_all_skips(self):
        out = io.StringIO()
        with mock.patch.object(crate_results, "plan", side_effect=RuntimeError("boom")), \
                mock.patch("sys.stdout", out), mock.patch("sys.stderr", io.StringIO()):
            crate_results.main(["plan", "/dev/null", "--", "-p", "a"])
        self.assertEqual(out.getvalue().strip(), "-p a")
        out = io.StringIO()
        with mock.patch.object(crate_results, "plan", return_value=[]), mock.patch("sys.stdout", out):
            crate_results.main(["plan", "/dev/null", "--", "-p", "a"])
        self.assertEqual(out.getvalue().strip(), crate_results.REUSED_ALL)

    def plan_change(self, paths, store=None, root=None, gone=()):
        """plan() for a change of `paths` (CI_PATHS_FILE, as ci_steps hands a step), `gone` deleted from the tree."""
        root = root or self.repo()
        for path in gone:
            subprocess.run(["git", "rm", "-q", path], cwd=root, check=True)
        listed = root / "changed-paths.txt"
        listed.write_text("".join(f"{p}\n" for p in paths))
        out = io.StringIO()
        runs = crate_results.plan(root / "state.json", list(self.ARGS), {"CI_PATHS_FILE": str(listed)}, root=root,
                                  store=CrateStore() if store is None else store, out=out)
        return runs, out.getvalue()

    def test_a_crate_no_changed_path_reaches_does_not_run(self):
        runs, out = self.plan_change(["cmux-tui/crates/c/src/lib.rs"])
        self.assertEqual(runs, ["-p", "b", "--lib", "--test", "tb"], "only b reaches c")
        self.assertIn("a not reached", out)
        runs, _ = self.plan_change(["shared/x.txt"])
        self.assertEqual(runs, ["-p", "a", "--lib", "--test", "ta"], "a's include_str! names shared/x.txt")
        runs, out = self.plan_change(["other/y.txt", "cmux-next-ios/App.swift"])
        self.assertEqual(runs, [], "a change no crate reads runs none: the step prints REUSED_ALL")
        self.assertIn("2 of 2 crates not reached", out)

    def test_a_deleted_path_still_reaches_the_crate_that_named_it(self):
        runs, _ = self.plan_change(["shared/x.txt"], gone=["shared/x.txt"])
        self.assertEqual(runs, ["-p", "a", "--lib", "--test", "ta"])
        runs, _ = self.plan_change(["cmux-tui/crates/c/src/old.rs"])
        self.assertEqual(runs, ["-p", "b", "--lib", "--test", "tb"], "a file c no longer has is still c's")

    def test_what_it_cannot_place_reaches_every_crate(self):
        for paths in (["cmux-tui/Cargo.lock"], ["ci/steps.toml"], ["schemas/settings/x.json"],
                      ["scripts/ci/crate_results.py"], ["ghostty-next"]):
            self.assertEqual(self.plan_change(paths)[0], self.ARGS, paths)
        root = self.repo()
        runs = crate_results.plan(root / "state.json", list(self.ARGS), {}, root=root, store=CrateStore(),
                                  out=io.StringIO())
        self.assertEqual(runs, self.ARGS, "no CI_PATHS_FILE: the change is unknown, every crate runs")

    def test_a_crate_not_reached_is_one_whose_key_the_change_leaves(self):
        # The narrowing is never weaker than the key: a crate it drops is one whose stored pass would have hit.
        base = self.keys()
        for changes in ({"cmux-tui/crates/c/src/lib.rs": "pub fn c() { 2; }\n"}, {"shared/x.txt": "y\n"},
                        {"other/y.txt": "w\n"}, {"cmux-tui/crates/b/src/lib.rs": "pub fn b() { 3; }\n"}):
            root = self.repo(changes)
            ws = crate_results.Workspace(crate_results.tree_files(root), crate_results.disk_reader(root))
            planned = crate_results.crates(ws, self.ARGS)
            moved = self.keys(changes)
            skipped = crate_results.unreached(ws, planned, list(changes), io.StringIO())
            self.assertTrue(skipped, changes)
            for name in skipped:
                self.assertEqual(moved[name], base[name], (changes, name))

    def test_no_store_still_skips_what_the_change_does_not_reach(self):
        with mock.patch.object(crate_results.ci_steps.StepResults, "from_env", return_value=None):
            root = self.repo()
            listed = root / "changed-paths.txt"
            listed.write_text("cmux-tui/crates/c/src/lib.rs\n")
            out = io.StringIO()
            runs = crate_results.plan(root / "state.json", list(self.ARGS), {"CI_PATHS_FILE": str(listed)},
                                      root=root, out=out)
        self.assertEqual(runs, ["-p", "b", "--lib", "--test", "tb"])
        self.assertIn("no store", out.getvalue())

    def test_the_step_plans_by_crate_and_posts_only_after_a_pass(self):
        run = ci_steps.load().steps[crate_results.STEP].run
        self.assertIn("crate_results.py plan", run)
        self.assertIn('[ "$plan" = REUSED_ALL ]', run)
        self.assertIn('[ -n "$plan" ] || plan="$all_members"', run, "an empty plan runs every crate")
        self.assertIn('[ "$status" -ne 0 ] || python3 ../scripts/ci/crate_results.py post', run)
        self.assertLess(run.index("crate_results.py plan"), run.index("rustup toolchain install"),
                        "a step whose crates all hit installs and compiles nothing")
        self.assertIn("scripts/ci/crate_results.py", ci_steps.load().steps[crate_results.STEP].inputs)


class FailFastTest(unittest.TestCase):
    """--fail-fast (CI_RUN_FAIL_FAST=1, pr-pipeline.yml's linux job): a blocking red stops further steps from
    starting (Leo: "de facto, im asking for 99% fewer minutes of ci time, period."; 253 of 493 linux runs red,
    3835 of 6006 runner-min, 11-28 17-20Z)."""

    def run_it(self, fail_fast: bool, red_blocks: bool = True, alone_on_red: bool = False):
        steps = {
            "cheap-red": ci_steps.Step(name="cheap-red", job="linux", run="exit 3", timeout=10, reuse=False,
                                       blocks=red_blocks),
            "heavy": ci_steps.Step(name="heavy", job="linux", run="touch ran-heavy", timeout=900, reuse=False),
        }
        tbl = ci_steps.Table(jobs={"linux": "x"}, steps=steps, setup={})
        with tempfile.TemporaryDirectory() as d:
            out = io.StringIO()
            old = os.getcwd()
            os.chdir(d)
            try:
                with mock.patch.object(ci_steps, "route", return_value={"linux": ["heavy", "cheap-red"]}):
                    code = ci_steps.run_job(tbl, "linux", None, out=out, workers=1, fail_fast=fail_fast,
                                            alone_on_red=alone_on_red)
                ran = os.path.exists("ran-heavy")
            finally:
                os.chdir(old)
        return code, out.getvalue(), ran

    def test_a_red_stops_the_steps_not_yet_started_and_cheap_ones_go_first(self) -> None:
        code, out, ran = self.run_it(True)
        self.assertEqual(code, 1, out)
        self.assertFalse(ran, out)
        self.assertIn("step heavy skipped: blocking step cheap-red failed (fail-fast)", out)

    def test_a_red_stops_a_step_already_running(self) -> None:
        # #67181's linux job (141274038697): red at 07:52:27, then 4.7 min more for a step already running.
        for alone_on_red in (False, True):
            with self.subTest(alone_on_red=alone_on_red), tempfile.TemporaryDirectory() as d:
                # The red waits for the other child to start. Only the cancellation case needs a long sleep.
                red = "while [ ! -f long-ready ]; do sleep 0.1; done; touch red-ready; exit 3"
                wait = "while [ ! -f red-ready ]; do sleep 0.1; done" if alone_on_red else "sleep 60"
                steps = {
                    "red-soon": ci_steps.Step(name="red-soon", job="linux", run=red, timeout=10, reuse=False),
                    "long": ci_steps.Step(name="long", job="linux", run=f"touch long-ready; {wait}; touch ran-long",
                                          timeout=900, reuse=False),
                }
                tbl = ci_steps.Table(jobs={"linux": "x"}, steps=steps, setup={})
                out = io.StringIO()
                old = os.getcwd()
                os.chdir(d)
                started = time.monotonic()
                try:
                    with mock.patch.object(ci_steps, "route", return_value={"linux": ["long", "red-soon"]}), \
                            mock.patch.object(ci_steps, "run_step", wraps=ci_steps.run_step) as run_step:
                        code = ci_steps.run_job(tbl, "linux", None, out=out, workers=2, fail_fast=True,
                                                alone_on_red=alone_on_red)
                    ran_long = os.path.exists("ran-long")
                finally:
                    os.chdir(old)
                self.assertEqual(code, 1, out.getvalue())
                if alone_on_red:
                    # The post-merge batch is that commit's only run: every step runs to its end.
                    long_call, = (c for c in run_step.call_args_list if c.args[0].name == "long")
                    self.assertIsNone(long_call.args[2])
                    self.assertTrue(ran_long, out.getvalue())
                    self.assertNotIn("stopped", out.getvalue())
                else:
                    self.assertLess(time.monotonic() - started, 20, out.getvalue())
                    self.assertFalse(ran_long, out.getvalue())
                    self.assertIn("step long stopped: blocking step red-soon failed (fail-fast)", out.getvalue())

    def test_off_runs_every_step(self) -> None:
        code, out, ran = self.run_it(False)
        self.assertEqual(code, 1, out)
        self.assertTrue(ran, out)

    def test_an_advisory_red_does_not_stop_the_rest(self) -> None:
        code, out, ran = self.run_it(True, red_blocks=False)
        self.assertEqual(code, 0, out)
        self.assertTrue(ran, out)

    def test_the_post_merge_batch_runs_everything(self) -> None:
        code, out, ran = self.run_it(True, alone_on_red=True)
        self.assertTrue(ran, out)

    def test_an_alone_step_runs_when_no_blocking_step_is_red(self) -> None:
        # 11-29 01:22Z, run 46210747087: an advisory red and an alone step under --fail-fast; the alone step's
        # run read a `red` that had been rebound from the Event to None, and the job died on AttributeError.
        steps = {
            "advisory-red": ci_steps.Step(name="advisory-red", job="linux", run="exit 3", timeout=10, reuse=False,
                                          blocks=False),
            "big": ci_steps.Step(name="big", job="linux", run="touch ran-big", timeout=900, reuse=False,
                                 alone=True),
        }
        tbl = ci_steps.Table(jobs={"linux": "x"}, steps=steps, setup={})
        with tempfile.TemporaryDirectory() as d:
            out = io.StringIO()
            old = os.getcwd()
            os.chdir(d)
            try:
                with mock.patch.object(ci_steps, "route", return_value={"linux": ["big", "advisory-red"]}):
                    code = ci_steps.run_job(tbl, "linux", None, out=out, workers=1, fail_fast=True)
                ran = os.path.exists("ran-big")
            finally:
                os.chdir(old)
        self.assertEqual(code, 0, out.getvalue())
        self.assertTrue(ran, out.getvalue())

    def test_the_linux_job_turns_it_on_with_an_off_switch(self) -> None:
        # Both linux jobs: the batch copy kept the old base-red off switch after the pr-pipeline one was fixed.
        for name in ("pr-pipeline.yml", "cmux-next-pr-pipeline-linux-batch.yml"):
            text = (ROOT / ".github" / "workflows" / name).read_text(encoding="utf-8")
            self.assertIn("CI_RUN_FAIL_FAST:", text, name)
            self.assertIn("vars.CI_PR_PIPELINE_LINUX_FAIL_FAST", text, name)
            # On a red base it stays on: the run leaves the base's red tooling-tests-N out, so nothing of the base's
            # is in the run for fail-fast to stop on; only an unreadable route (every step runs) turns it off.
            self.assertNotIn("steps.tooling-tests-base-red.outputs.base_red != 'true'", text, name)
            self.assertIn("export CI_RUN_FAIL_FAST=0", text, name)


# RFD 0212 (conflict-free by construction). Leo: "we ought to also have better architecture, better tests, etc. things
# should conflict less and run fastter and be easier to work with and to deploy faster". ci/steps.toml takes no new
# step: a step is its own file, ci/steps.d/NAME.toml, so two pull requests that each add a step never conflict.
# Moving a step out lowers this; nothing raises it.
STEPS_TOML_MAX_STEPS = 127


class StepFilesTest(unittest.TestCase):
    """ci/steps.d/NAME.toml: one step per file, merged into the table by ci_steps.load."""

    def tree(self, tmp: str, table: str, entries: dict[str, str]) -> Path:
        path = Path(tmp, "ci", "steps.toml")
        (path.parent / ci_steps.ENTRIES).mkdir(parents=True)
        path.write_text(f'[jobs]\nlinux = "l"\nadvisory = "a"\n{table}', encoding="utf-8")
        for name, text in entries.items():
            (path.parent / ci_steps.ENTRIES / f"{name}.toml").write_text(text, encoding="utf-8")
        return path

    def test_ci_steps_toml_takes_no_new_step(self) -> None:
        text = (ROOT / "ci" / "steps.toml").read_text(encoding="utf-8")
        count = len(re.findall(r"^\[step\.", text, flags=re.M))
        self.assertLessEqual(count, STEPS_TOML_MAX_STEPS,
                             "a new step is its own file, ci/steps.d/NAME.toml holding [step.NAME] (RFD 0212)")

    def test_the_repo_table_loads_with_its_step_files(self) -> None:
        loaded = ci_steps.load()
        for name in ci_steps.entry_texts():
            self.assertIn(name, loaded.steps)
        self.assertEqual(set(ci_steps.raw_steps()), set(loaded.steps))

    def test_step_files_merge_into_the_table(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            path = self.tree(tmp, '[step.a]\njob = "linux"\nrun = "true"\n',
                             {"b": '# b\n[step.b]\njob = "linux"\ninputs = ["web/**"]\nrun = "true"\n'})
            loaded = ci_steps.load(path)
            self.assertEqual(sorted(loaded.steps), ["a", "b"])
            self.assertEqual(loaded.steps["b"].inputs, ("web/**",))
            self.assertIn("[step.b]", "".join(ci_steps.table_texts(path)))

    def test_a_step_file_holds_its_own_step_only(self) -> None:
        bad = {
            "b": '[step.c]\njob = "linux"\nrun = "true"\n',
            "two": '[step.two]\njob = "linux"\nrun = "true"\n[step.three]\njob = "linux"\nrun = "true"\n',
            "jobs": '[jobs]\nx = "y"\n[step.jobs]\njob = "linux"\nrun = "true"\n',
            "a": '[step.a]\njob = "linux"\nrun = "true"\n',  # already in ci/steps.toml
            "broken": "[step.broken\n",
        }
        for name, text in bad.items():
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                path = self.tree(tmp, '[step.a]\njob = "linux"\nrun = "true"\n', {name: text})
                with self.assertRaises(ci_steps.TableError):
                    ci_steps.load(path)

    def test_a_step_file_routes_its_own_step_only(self) -> None:
        t = table('[step.a]\njob = "linux"\ninputs = ["web/**"]\nrun = "true"\n'
                  '[step.b]\njob = "linux"\ninputs = ["web/**"]\nrun = "true"')
        self.assertEqual(ci_steps.route(t, ["ci/steps.d/b.toml"]), {"linux": ["b"]})
        self.assertEqual(ci_steps.route(t, ["ci/steps.d/zzz.toml"]), {})
        self.assertEqual(ci_steps.step_file("ci/steps.d/b.toml"), "b")
        self.assertIsNone(ci_steps.step_file("ci/steps.d/sub/b.toml"))

    def test_every_sparse_checkout_of_the_table_has_its_step_files(self) -> None:
        for workflow in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            lines = workflow.read_text(encoding="utf-8").splitlines()
            for index, line in enumerate(lines):
                if line.strip() == "ci/steps.toml":
                    block = {l.strip() for l in lines[max(0, index - 40):index + 40]}
                    with self.subTest(workflow=workflow.name, line=index + 1):
                        self.assertIn("ci/steps.d/", block, "a checkout of ci/steps.toml checks out ci/steps.d/ too")



class BaseLinuxShards(unittest.TestCase):
    """cmux-next-base-linux.yml runs the linux job as shard legs (2026-12-06). One leg ran the 23 `alone` steps one at
    a time: run 47712777649 spent 40 of its 72.5 min there and 5 runs took 1 to 3.5 h. Leo: "the highest priority is
    just finishing up ci". Each leg's alone steps' bounds stay under ALONE_LEG_CAP_S, every shard runs once, and each
    leg records its own tip and marker; base_red_excuse.py joins the legs back into 'base linux' (joined_legs)."""

    ALONE_LEG_CAP_S = 4 * 3600  # one leg held 653 min of alone-step bounds before the split

    def test_budget_skips_are_never_passes_or_flakes(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-base-linux.yml").read_text())
        script = next(s["run"] for s in wf["jobs"]["linux"]["steps"]
                      if s.get("name", "").startswith("Run the routed"))
        skip = "::notice title=Step table::step tui skipped: 168 s of the job's budget left (a later run takes its turn)"
        cut = "::warning title=Step table::step tui was cut at the job's budget after 601 s (no verdict)"
        red = "::error title=TUI::step tui exited 1; see its log group"
        mixed = red.replace("step tui", "step lint") + "\n" + skip
        for first, second, status, flaky in [(mixed, skip, 1, False), (mixed, "", 0, True),
                                             (red, skip, 1, False), (red, cut, 1, False),
                                             (skip, "", 0, False), (cut, skip, 1, False),
                                             (red, "", 0, True), (red, red, 1, False)]:
            with self.subTest(first=first, second=second), tempfile.TemporaryDirectory() as tmp:
                runner = Path(tmp, "ci/run")
                runner.parent.mkdir()
                runner.write_text('''#!/bin/bash
echo "$*" >> calls
if [[ -e started ]]; then
    echo "$SECOND"
    exit "$SECOND_CODE"
fi
touch started
echo "$FIRST"
exit "$FIRST_CODE"
''')
                runner.chmod(0o755)
                env = dict(os.environ, TABLE_JOB="linux", RUNNER_TEMP=tmp, GITHUB_STEP_SUMMARY=f"{tmp}/summary",
                           FIRST=first, SECOND=second, FIRST_CODE=str(int(first in (red, mixed))),
                           SECOND_CODE=str(int(second == red)), PATHS_FILE="")
                result = subprocess.run(["bash", "-eo", "pipefail", "-c", script], cwd=tmp, env=env,
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, status, result.stdout + result.stderr)
                self.assertEqual("Flaky on the base" in result.stdout, flaky)
                self.assertEqual(Path(tmp, "calls").read_text().splitlines(),
                                 ["run --job linux", "run --job linux --only " + ("lint,tui" if first == mixed else "tui")])

    def legs(self) -> list[dict]:
        wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-base-linux.yml").read_text())
        return [leg for leg in wf["jobs"]["linux"]["strategy"]["matrix"]["include"] if leg["job"] == "linux"]

    def test_no_base_linux_leg_runs_more_alone_bounds_than_the_cap(self) -> None:
        legs = self.legs()
        shards = [ci_steps.parse_shard(leg.get("shard")) for leg in legs]
        count = len(legs)
        self.assertGreater(count, 1)
        self.assertEqual(sorted(shards), [(i, count) for i in range(1, count + 1)])
        tab = ci_steps.load()
        owner = ci_steps.shard_of(tab, "linux", count)
        alone = [s for s in tab.steps.values() if s.job == "linux" and s.alone and not s.remote]
        load = [sum(s.timeout for s in alone if owner[s.name] == i) for i in range(1, count + 1)]
        self.assertLessEqual(max(load), self.ALONE_LEG_CAP_S, load)
        # every step of the job is on exactly one leg
        self.assertEqual(set(owner), {s.name for s in tab.steps.values() if s.job == "linux"})

    def test_each_leg_records_its_own_tip_and_names_its_shard(self) -> None:
        legs = self.legs()
        self.assertEqual(len({leg["key"] for leg in legs}), len(legs))
        for leg in legs:
            self.assertEqual(leg["name"], f"base linux ({leg['shard']})")
        wf = (ROOT / ".github/workflows/cmux-next-base-linux.yml").read_text()
        self.assertIn("CI_RUN_SHARD: ${{ matrix.shard }}", wf)
        self.assertIn('green-tip-$TIP_KEY"', wf)
        self.assertIn("name: base-green-${{ matrix.key }}", wf)
        self.assertIn('"base-$TIP_KEY-tip" "base-$TABLE_JOB-tip"', wf)

    def test_base_linux_runs_and_records_only_the_coalesced_window(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-base-linux.yml").read_text())
        coalesce = wf["jobs"]["coalesce"]
        self.assertEqual(coalesce["uses"], "./.github/workflows/base-coalesce.yml")
        self.assertEqual(coalesce["with"]["key"], "cmux-next-base-linux")
        self.assertEqual(coalesce["with"]["hold_minutes"], 20)
        self.assertIn("CMUX_NEXT_BASE_LINUX_COALESCE", coalesce["with"]["no_coalesce"])

        linux = wf["jobs"]["linux"]
        # coalesce is the one job that decides whether the window runs.
        needs = [linux["needs"]] if isinstance(linux["needs"], str) else linux["needs"]
        self.assertIn("coalesce", needs)
        self.assertEqual(set(needs), {"coalesce"}, needs)
        self.assertIn("needs.coalesce.outputs.run != 'false'", linux["if"])

        record = wf["jobs"]["record"]
        self.assertEqual(record["needs"], ["coalesce", "linux"])
        self.assertIn("needs.coalesce.outputs.run != 'false'", record["if"])

class TerminalFindRelocationGateTest(unittest.TestCase):
    def test_only_complete_wait_pattern_layouts_reach_cargo(self) -> None:
        run = ci_steps.load().steps["cmux-next-terminal-find"].run
        names = ("wait_pattern.rs", "wait_pattern_tests.rs")
        paths = [Path("cmux-tui/crates") / crate / "src" / name
                 for crate in ("cmux-tui-core", "cmux-terminal-find") for name in names]
        for mask in range(16):
            with self.subTest(mask=mask), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                (root / "cmux-tui").mkdir()
                for index, path in enumerate(paths):
                    if mask & (1 << index):
                        (root / path).parent.mkdir(parents=True, exist_ok=True)
                        (root / path).touch()
                marker = root / "invoked"
                cargo = root / "cargo"
                cargo.write_text(
                    '#!/bin/sh\n'
                    'touch "$MARKER"\n'
                    'printf "%s\\n" '
                    '"test wait_pattern::tests::an_invalid_pattern_says_why_on_one_line ... ok" '
                    '"test wait_pattern::tests::w4j_anchors_match_at_each_line_unless_the_pattern_turns_multi_line_off ... ok"\n'
                )
                cargo.chmod(0o755)
                result = subprocess.run(
                    ["bash", "-c", run], cwd=root,
                    env={**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"],
                         "MARKER": str(marker)},
                    capture_output=True, text=True, timeout=120,
                )
                valid = mask in (3, 12)
                self.assertEqual(result.returncode == 0, valid, result.stdout + result.stderr)
                self.assertEqual(marker.exists(), valid, "invalid layout must fail before Cargo")



class HelmAndShotdiffStepMigrationTest(unittest.TestCase):
    """helm-chart and shotdiff run on feat-cmux-next pull requests through ci/steps.d
    (land_gate = true) instead of standalone GitHub Actions PR workflow runs."""

    def test_helm_chart_and_shotdiff_route_at_land_and_ignore_feat_cmux_next_pr_triggers(self) -> None:
        table = ci_steps.load()
        cases = (
            ("helm-chart", "helm-chart.yml", "deploy/helm/cmux-agent-host/Chart.yaml", "cmux-tui/crates/cmux-shotdiff/src/lib.rs"),
            ("shotdiff", "shotdiff.yml", "cmux-tui/crates/cmux-shotdiff/src/lib.rs", "deploy/helm/cmux-agent-host/Chart.yaml"),
        )
        for step_name, wf_name, hit, miss in cases:
            with self.subTest(step=step_name):
                self.assertIn(step_name, table.steps)
                step = table.steps[step_name]
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.tier, "push")
                self.assertTrue(step.land_gate)
                self.assertFalse(step.pr_scope)
                self.assertIn(step_name, ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
                self.assertNotIn(step_name, ci_steps.nightly_gate_steps(table, [miss], ["linux"]))
                wf = _safe_load_yaml((ROOT / ".github/workflows" / wf_name).read_text(encoding="utf-8"))
                on = wf.get("on", wf.get(True))
                self.assertEqual(on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])

    def test_shell_integration_and_session_move_steps_migrate_off_feat_cmux_next_pr_triggers(self) -> None:
        table = ci_steps.load()

        shell_step = table.steps["shell-integration"]
        self.assertEqual(shell_step.job, "linux")
        self.assertEqual(shell_step.tier, "pr")
        self.assertTrue(shell_step.land_gate)
        self.assertFalse(shell_step.pr_scope)
        self.assertEqual(shell_step.needs, ())
        self.assertIn("tests/test_shell_claude_rereports_pwd.py", shell_step.run)
        for hit in ("Resources/shell-integration/cmux-zsh-integration.zsh", "tests/test_shell_claude_rereports_pwd.py"):
            self.assertIn("shell-integration", ci_steps.route(table, [hit], pr_scope=True).get("linux", []))
            self.assertIn("shell-integration", ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
            self.assertIn("shell-integration", ci_steps.controller_land_gates(table, [hit]))
        self.assertNotIn("shell-integration", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        zsh_step = table.steps["zsh-head-watch"]
        self.assertEqual(zsh_step.job, "mac")
        self.assertTrue(zsh_step.land_gate)
        self.assertFalse(zsh_step.pr_scope)
        self.assertIn("tests/test_zsh_git_head_watch_no_fork.py", zsh_step.run)
        for hit in ("Resources/shell-integration/cmux-zsh-integration.zsh", "tests/test_zsh_git_head_watch_no_fork.py"):
            self.assertIn("zsh-head-watch", ci_steps.route(table, [hit], pr_scope=True).get("mac", []))
            self.assertIn("zsh-head-watch", ci_steps.nightly_gate_steps(table, [hit], ["mac"]))
        self.assertNotIn("zsh-head-watch", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("mac", []))

        shell_wf = _safe_load_yaml((ROOT / ".github/workflows/cmux-next-shell-integration.yml").read_text(encoding="utf-8"))
        shell_on = shell_wf.get("on", shell_wf.get(True))
        self.assertEqual(shell_on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])
        self.assertNotIn("branches", shell_on["pull_request"])
        self.assertIn("push", shell_on)
        self.assertIn("workflow_dispatch", shell_on)

        move_step = table.steps["session-move-tests"]
        self.assertEqual(move_step.job, "linux")
        self.assertEqual(move_step.tier, "push")
        self.assertTrue(move_step.land_gate)
        self.assertFalse(move_step.pr_scope)
        self.assertTrue(move_step.alone)
        self.assertIn("rust", move_step.needs)
        self.assertEqual(move_step.timeout, 900)
        self.assertIn("export RUST_TEST_THREADS=", move_step.run)
        self.assertIn("cargo-mem-jobs.sh", move_step.run)
        self.assertIn("--cpu-quota", move_step.run)
        self.assertIn("cargo test --locked -p acpmux --test transfer_cli", move_step.run)
        for hit in ("cmux-tui/crates/acpmux/tests/transfer_cli.rs", "cmux-tui/crates/acpmux/src/store.rs"):
            self.assertIn("session-move-tests", ci_steps.route(table, [hit], pr_scope=True).get("linux", []))
            self.assertIn("session-move-tests", ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
        self.assertNotIn("session-move-tests", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        move_wf = _safe_load_yaml((ROOT / ".github/workflows/session-move-tests.yml").read_text(encoding="utf-8"))
        move_on = move_wf.get("on", move_wf.get(True))
        self.assertEqual(move_on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])
        self.assertIn("push", move_on)
        self.assertIn("workflow_dispatch", move_on)


class CasReplayAndRequiredChecksDriftStepMigrationTest(unittest.TestCase):
    """cmux-cas-replay and required-checks-drift run on feat-cmux-next pull requests through
    ci/steps.d (land_gate = true) instead of standalone GitHub Actions PR workflow runs."""

    def test_cas_replay_and_required_checks_drift_route_at_land_and_ignore_feat_cmux_next_pr_triggers(self) -> None:
        table = ci_steps.load()
        cases = (
            (
                "cmux-cas-replay",
                "cmux-cas-replay.yml",
                "cmux-tui/crates/cmux-cas/src/lib.rs",
                "scripts/ci/required_status_checks.py",
            ),
            (
                "required-checks-drift",
                "required-checks-drift.yml",
                "scripts/ci/required_status_checks.py",
                "cmux-tui/crates/cmux-cas/src/lib.rs",
            ),
        )
        for step_name, wf_name, hit, miss in cases:
            with self.subTest(step=step_name):
                self.assertIn(step_name, table.steps)
                step = table.steps[step_name]
                self.assertEqual(step.job, "linux")
                self.assertEqual(step.tier, "push")
                self.assertTrue(step.land_gate)
                self.assertFalse(step.pr_scope)
                self.assertIn(step_name, ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
                self.assertNotIn(step_name, ci_steps.nightly_gate_steps(table, [miss], ["linux"]))
                wf = _safe_load_yaml((ROOT / ".github/workflows" / wf_name).read_text(encoding="utf-8"))
                on = wf.get("on", wf.get(True))
                self.assertEqual(on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])


class AgentBrandsAuthRefreshAndSchemaGateStepMigrationTest(unittest.TestCase):
    """agent-brands-swift, auth-refresh-tests, and cmux-vm-schema-gate run on feat-cmux-next
    pull requests through ci/steps.d instead of standalone GitHub Actions PR jobs."""

    def test_agent_brands_swift_and_auth_refresh_migrate_off_feat_cmux_next_pr_triggers(self) -> None:
        table = ci_steps.load()
        cases = (
            (
                "agent-brands-swift",
                "agent-brands.yml",
                ("Packages/Shared/CmuxAgentBrands/Sources/CmuxAgentBrands/Brand.swift", "design/agent-icons/manifest.json"),
                "swift test --package-path Packages/Shared/CmuxAgentBrands",
            ),
            (
                "auth-refresh-tests",
                "auth-refresh-tests.yml",
                (
                    "Packages/Shared/CmuxAuthRuntime/Sources/CmuxAuthRuntime/Auth.swift",
                    "Packages/macOS/CmuxPhonePush/Sources/CmuxPhonePush/Push.swift",
                    "vendor/stack-auth-swift-sdk-prerelease/Package.swift",
                ),
                "swift test --package-path Packages/Shared/CmuxAuthRuntime",
            ),
        )
        for step_name, wf_name, hits, expected_cmd in cases:
            with self.subTest(step=step_name):
                step = table.steps[step_name]
                self.assertEqual(step.job, "mac")
                self.assertFalse(step.pr_scope)
                self.assertIn("./scripts/select-ci-xcode.sh", step.run)
                self.assertIn(expected_cmd, step.run)
                for hit in hits:
                    self.assertIn(step_name, ci_steps.route(table, [hit], pr_scope=True).get("mac", []))
                self.assertNotIn(step_name, ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("mac", []))
                wf = _safe_load_yaml((ROOT / ".github/workflows" / wf_name).read_text(encoding="utf-8"))
                on = wf.get("on", wf.get(True))
                self.assertEqual(on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])
                self.assertIn("workflow_dispatch", on)

    def test_cmux_vm_schema_gate_routes_at_land_and_skips_feat_cmux_next_prs_in_release_rails(self) -> None:
        table = ci_steps.load()
        step = table.steps["cmux-vm-schema-gate"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertTrue(step.alone)
        self.assertEqual(step.needs, ("bun", "node"))
        self.assertIn('flock "$CI_TOOLS/bun-install.lock" bun install --frozen-lockfile', step.run)
        self.assertIn("bun run typecheck", step.run)
        self.assertIn("bun run test:pg", step.run)
        for hit in (
            "workers/cmux-vm/migrations/0001_init.sql",
            "workers/cmux-vm/src/db/schema-requirements.ts",
            "workers/cmux-vm/test/node/schema.test.ts",
        ):
            self.assertIn("cmux-vm-schema-gate", ci_steps.route(table, [hit], pr_scope=True).get("linux", []))
            self.assertIn("cmux-vm-schema-gate", ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
        self.assertNotIn("cmux-vm-schema-gate", ci_steps.route(table, ["workers/cmux-vm/openapi.json"], pr_scope=True).get("linux", []))
        self.assertNotIn("cmux-vm-schema-gate", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        wf = _safe_load_yaml((ROOT / ".github/workflows/release-rails.yml").read_text(encoding="utf-8"))
        cond = str(wf["jobs"]["cmux-vm-schema-gate"].get("if", ""))
        self.assertIn("(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')", cond)
        self.assertNotIn("github.base_ref != 'feat-cmux-next'", str(wf["jobs"]["rails"].get("if", "")))


class IrohV2AndTerminalHangStepMigrationTest(unittest.TestCase):
    """iroh-v2-backend and terminal-hang-phase-attribution run on feat-cmux-next
    pull requests through ci/steps.d instead of standalone GitHub Actions PR jobs."""

    def test_iroh_v2_backend_routes_at_land_and_ignores_feat_cmux_next_prs(self) -> None:
        table = ci_steps.load()
        step = table.steps["iroh-v2-backend"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertTrue(step.alone)
        self.assertEqual(step.needs, ("bun", "node"))
        self.assertIn('flock "$CI_TOOLS/bun-install.lock" bun install --frozen-lockfile', step.run)
        self.assertIn("bun run check", step.run)
        self.assertIn("bun run test:runtime", step.run)
        self.assertIn("bunx wrangler deploy --env staging --dry-run", step.run)
        self.assertIn("bunx wrangler deploy --env production --dry-run", step.run)
        for hit in (
            "workers/iroh-v2/src/index.ts",
            "workers/iroh-v2/package.json",
            ".node-version-22",
            ".github/workflows/iroh-v2.yml",
        ):
            self.assertIn("iroh-v2-backend", ci_steps.route(table, [hit], pr_scope=True).get("linux", []))
            self.assertIn("iroh-v2-backend", ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
        self.assertNotIn("iroh-v2-backend", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        wf = _safe_load_yaml((ROOT / ".github/workflows/iroh-v2.yml").read_text(encoding="utf-8"))
        on = wf.get("on", wf.get(True))
        self.assertEqual(on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])
        self.assertEqual(on["push"].get("branches"), ["main"])
        self.assertIn("workflow_dispatch", on)

    def test_terminal_hang_phase_attribution_migrates_off_feat_cmux_next_pr_triggers(self) -> None:
        table = ci_steps.load()
        step = table.steps["terminal-hang-phase-attribution"]
        self.assertEqual(step.job, "mac")
        self.assertFalse(step.pr_scope)
        self.assertIn("./scripts/select-ci-xcode.sh", step.run)
        self.assertIn("swift test --package-path Packages/Shared/CMUXMobileCore --filter TerminalWorkIntervalTests", step.run)
        self.assertIn("swiftpm_prefetch_binary_artifacts.py --package-path Packages/Shared/CmuxSentryTelemetry", step.run)
        self.assertIn("swift test --package-path Packages/Shared/CmuxSentryTelemetry --force-resolved-versions", step.run)
        self.assertIn("trap cleanup EXIT", step.run)
        for hit in (
            "Packages/Shared/CMUXMobileCore/Sources/CMUXMobileCore/TerminalWorkInterval.swift",
            "Packages/Shared/CmuxSentryTelemetry/Sources/CmuxSentryTelemetry/TerminalWorkSentryContext.swift",
            "cmux.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
            "scripts/ci/swiftpm_prefetch_binary_artifacts.py",
        ):
            self.assertIn("terminal-hang-phase-attribution", ci_steps.route(table, [hit], pr_scope=True).get("mac", []))
        self.assertNotIn("terminal-hang-phase-attribution", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("mac", []))

        wf = _safe_load_yaml((ROOT / ".github/workflows/terminal-hang-diagnostics.yml").read_text(encoding="utf-8"))
        on = wf.get("on", wf.get(True))
        self.assertEqual(on["pull_request"].get("branches-ignore"), ["feat-cmux-next"])
        self.assertIn("workflow_dispatch", on)


class Bash32ParseStepMigrationTest(unittest.TestCase):
    """bash32-parse runs on feat-cmux-next pull requests
    through ci/steps.d instead of standalone GitHub Actions PR jobs."""

    def test_bash32_parse_routes_at_land_and_skips_feat_cmux_next_prs(self) -> None:
        table = ci_steps.load()
        step = table.steps["bash32-parse"]
        self.assertEqual(step.job, "linux")
        self.assertEqual(step.tier, "push")
        self.assertTrue(step.land_gate)
        self.assertFalse(step.pr_scope)
        self.assertFalse(step.alone)
        self.assertEqual(step.needs, ())
        self.assertIn("./scripts/ci/build-bash32.sh", step.run)
        self.assertIn("./scripts/ci/check-bash32-parse.sh --every", step.run)
        self.assertIn("tests/test_bash32_parse_guard.sh", step.run)
        for hit in (
            "scripts/ci/check-bash32-parse.sh",
            "scripts/ci/build-bash32.sh",
            "tests/test_bash32_parse_guard.sh",
            "scripts/cmux-next/generate-third-party-notices.sh",
            ".github/workflows/signing-keychain-macos.yml",
        ):
            self.assertIn("bash32-parse", ci_steps.route(table, [hit], pr_scope=True).get("linux", []))
            self.assertIn("bash32-parse", ci_steps.nightly_gate_steps(table, [hit], ["linux"]))
        self.assertNotIn("bash32-parse", ci_steps.route(table, ["docs/unrelated.md"], pr_scope=True).get("linux", []))

        wf = _safe_load_yaml((ROOT / ".github/workflows/signing-keychain-macos.yml").read_text(encoding="utf-8"))
        cond = str(wf["jobs"]["bash32-syntax"].get("if") or "")
        self.assertIn("github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next'", cond)


class NoOpFeatCmuxNextTriggerTest(unittest.TestCase):
    """Detector: a workflow whose pull_request jobs all unconditionally skip
    feat-cmux-next must also exclude feat-cmux-next in on.pull_request (branches or branches-ignore)
    so GitHub never starts a no-op workflow run on feat-cmux-next PRs."""

    def test_no_workflow_triggers_pull_request_on_feat_cmux_next_only_to_skip_every_job(self) -> None:
        offenders: list[str] = []
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            doc = _safe_load_yaml(path.read_text(encoding="utf-8"))
            if not isinstance(doc, dict):
                continue
            on = doc.get("on", doc.get(True))
            if not isinstance(on, dict) or "pull_request" not in on:
                continue
            pr = on["pull_request"] or {}
            if not isinstance(pr, dict):
                pr = {}
            if "feat-cmux-next" in (pr.get("branches-ignore") or []):
                continue
            branches = pr.get("branches")
            if branches and "feat-cmux-next" not in branches and not any("*" in str(b) for b in branches):
                continue
            jobs = doc.get("jobs") or {}
            if not jobs:
                continue
            ifs = [str((j or {}).get("if") or "") for j in jobs.values() if isinstance(j, dict)]
            if ifs and all(
                "(github.event_name != 'pull_request' || github.base_ref != 'feat-cmux-next')" in cond
                for cond in ifs
            ):
                offenders.append(path.name)
        self.assertEqual(
            offenders,
            [],
            "these workflows unconditionally skip every job on feat-cmux-next PRs; add "
            "branches-ignore: [feat-cmux-next] to on.pull_request so GitHub starts no no-op run",
        )


class ReactAppsCheckBundleStepTest(unittest.TestCase):
    """Webview test shards download prebuilt head bundles and never bundle the macOS app's native
    cmux-cloud-v2-bridge binary; skip the redundant bridge compile and bound the bundle step."""

    def test_react_apps_check_skips_cloud_v2_bridge_and_bounds_bundle_step(self) -> None:
        wf = _safe_load_yaml((ROOT / ".github/workflows/ci-web.yml").read_text(encoding="utf-8"))
        steps = wf["jobs"]["react-apps-check-shard"]["steps"]
        step = next(s for s in steps if s.get("name") == "Build the web bundles")
        self.assertEqual(step.get("timeout-minutes"), 10)
        self.assertEqual(str((step.get("env") or {}).get("CMUX_SKIP_CLOUD_V2_BRIDGE")), "1")
        script = (ROOT / "scripts/cmux-next/build-web-bundles.sh").read_text(encoding="utf-8")
        self.assertIn('[ "${CMUX_SKIP_CLOUD_V2_BRIDGE:-0}" != 1 ]', script)


class IOSWorkflowPathOverroutingTest(unittest.TestCase):
    """iOS workflows must not wake up on unrelated Packages/macOS/CmuxNext or pure webviews diffs,
    while still triggering on every iOS/shared/mobile-host path they genuinely depend on."""

    @staticmethod
    def _matches_paths(files: list[str], patterns: list[str]) -> bool:
        for f in files:
            matched = False
            for pat in patterns:
                neg = pat.startswith("!")
                raw = pat[1:] if neg else pat
                if ci_steps.glob_pattern(raw).match(f):
                    matched = not neg
            if matched:
                return True
        return False

    def _pr_paths(self, wf_name: str) -> list[str]:
        doc = _safe_load_yaml((ROOT / ".github/workflows" / wf_name).read_text(encoding="utf-8"))
        on = doc.get("on", doc.get(True))
        paths = (on.get("pull_request") or {}).get("paths")
        self.assertIsInstance(paths, list, f"{wf_name} must define on.pull_request.paths")
        return paths

    def test_macos_only_and_webviews_only_prs_do_not_wake_ios_workflows(self) -> None:
        macos_cef = ["Packages/macOS/CmuxNext/Sources/CmuxNextBrowser/CEF/CEFTab.swift"]
        webviews_only = ["webviews/src/agent-session/acpmux/newtab/NewTabScreen.tsx"]
        for wf in ("test-ios.yml", "cmux-next-ios-verify-auto.yml", "ios-e2e.yml"):
            paths = self._pr_paths(wf)
            self.assertFalse(self._matches_paths(macos_cef, paths), f"{wf} must not trigger on {macos_cef}")
            self.assertFalse(self._matches_paths(webviews_only, paths), f"{wf} must not trigger on {webviews_only}")

    def test_genuine_ios_and_mobile_host_paths_still_wake_ios_workflows(self) -> None:
        test_ios_paths = self._pr_paths("test-ios.yml")
        for hit in (
            "ios/CmuxiOS/Sources/App.swift",
            "Packages/iOS/CmuxMobileSupport/Sources/A.swift",
            "Packages/Shared/CMUXMobileCore/Sources/A.swift",
            "Packages/macOS/CmuxPhonePush/Sources/A.swift",
        ):
            self.assertTrue(self._matches_paths([hit], test_ios_paths), f"test-ios.yml missed {hit}")

        verify_paths = self._pr_paths("cmux-next-ios-verify-auto.yml")
        for hit in (
            "cmux-next-ios/App/Main.swift",
            "Packages/iOS/CmuxTabsKit/Sources/A.swift",
            "Packages/Shared/CmuxHomeCore/Sources/A.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextMobile/MobileHost/MobileHostLaunch.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextMobileHost/IPhoneHostService.swift",
        ):
            self.assertTrue(self._matches_paths([hit], verify_paths), f"cmux-next-ios-verify-auto.yml missed {hit}")

        e2e_paths = self._pr_paths("ios-e2e.yml")
        for hit in (
            "ios/CmuxiOS/Sources/App.swift",
            "Packages/iOS/CmuxMobileSupport/Sources/A.swift",
            "Packages/Shared/CMUXMobileCore/Sources/A.swift",
            "Packages/macOS/CmuxPhonePush/Sources/A.swift",
            "Packages/macOS/CmuxRemote/Sources/A.swift",
            "Packages/macOS/CmuxNext/Sources/CmuxNextMobileHost/IPhoneHostService.swift",
            "workers/iroh-v2/src/index.ts",
            "scripts/e2e/ios-e2e-run.sh",
        ):
            self.assertTrue(self._matches_paths([hit], e2e_paths), f"ios-e2e.yml missed {hit}")

_ST_HEAVY_CLASSES = (
    "SetupTest",
    "PipelineTest",
    "StepResultsTest",
    "CrateResults",
    "AgentBrandsAuthRefreshAndSchemaGateStepMigrationTest",
    "NightlyGateTest",
    "RunnerTest",
    "SwiftTestCompileGateTest",
    "WebBrowserStepsTest",
    "RustToolCompileCacheTest",
    "PrChecksAdvisoryJobTest",
    "IosJobTest",
    "NoOpFeatCmuxNextTriggerTest",
    "NamedStepTest",
)


def _st_usable_cpus() -> int:
    cpus = os.cpu_count() or 1
    candidates = [Path("/sys/fs/cgroup/cpu.max")]
    try:
        for line in Path("/proc/self/cgroup").read_text(encoding="utf-8").splitlines():
            parts = line.split(":", 2)
            if len(parts) == 3 and parts[2].startswith("/"):
                rel = parts[2].lstrip("/")
                if rel:
                    candidates.insert(0, Path("/sys/fs/cgroup") / rel / "cpu.max")
    except OSError:
        pass
    for cg in candidates:
        try:
            raw = cg.read_text(encoding="utf-8").split()
            if len(raw) == 2 and raw[0] != "max":
                quota, period = int(raw[0]), int(raw[1])
                if quota > 0 and period > 0:
                    cpus = min(cpus, max(1, (quota + period - 1) // period))
                    break
        except OSError:
            continue
    return max(1, cpus)


def _run_st_item(item: tuple[str, str]) -> tuple[str, str, int, list[tuple[str, str]], list[tuple[str, str]], list[tuple[str, str]], int, list[str]]:
    cls_name, method_name = item
    cls = globals()[cls_name]
    case = cls(method_name)
    result = unittest.TestResult()
    case.run(result)
    return (
        cls_name,
        method_name,
        result.testsRun,
        [(str(t), tb) for t, tb in result.failures],
        [(str(t), tb) for t, tb in result.errors],
        [(str(t), reason) for t, reason in result.skipped],
        len(result.expectedFailures),
        [str(t) for t in result.unexpectedSuccesses],
    )


def _collect_st_items() -> list[tuple[str, str]]:
    mod = sys.modules[__name__]
    loader = unittest.defaultTestLoader
    priority = {name: i for i, name in enumerate(_ST_HEAVY_CLASSES)}
    seen: set[type] = set()
    classes: list[tuple[int, str, type]] = []
    for name in sorted(dir(mod)):
        obj = getattr(mod, name)
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and getattr(mod, obj.__name__, None) is obj
            and obj not in seen
        ):
            seen.add(obj)
            classes.append((priority.get(obj.__name__, len(priority)), obj.__name__, obj))
    classes.sort(key=lambda row: (row[0], row[1]))
    items: list[tuple[str, str]] = []
    for _, cls_name, cls in classes:
        for method_name in loader.getTestCaseNames(cls):
            items.append((cls_name, method_name))
    return items


def _run_parallel_main() -> int:
    verbose = any(arg in ("-v", "--verbose") for arg in sys.argv[1:])
    items = _collect_st_items()
    workers = min(8, _st_usable_cpus(), max(1, len(items)))
    t0 = time.monotonic()
    setUpModule()
    # Pre-warm read-only caches and template repos once before fork() so all workers share them via COW.
    ci_steps.load()
    for wf_path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
        _safe_load_yaml(wf_path.read_text(encoding="utf-8"))
    NightlyGateTest.setUpClass()
    StepResultsTest._ensure_template()
    CrateResults._ensure_template()
    total_run = 0
    failures: list[tuple[str, str]] = []
    errors: list[tuple[str, str]] = []
    skipped: list[tuple[str, str]] = []
    expected_failures = 0
    unexpected_successes: list[str] = []
    try:
        ctx = multiprocessing.get_context("fork")
        with ctx.Pool(processes=workers) as pool:
            try:
                for cls_name, method_name, run_n, f_list, e_list, s_list, ef_n, us_list in pool.imap_unordered(
                    _run_st_item, items, chunksize=2
                ):
                    total_run += run_n
                    failures.extend(f_list)
                    errors.extend(e_list)
                    skipped.extend(s_list)
                    expected_failures += ef_n
                    unexpected_successes.extend(us_list)
                    if verbose:
                        status = "ERROR" if e_list else ("FAIL" if f_list else ("skipped" if s_list else "ok"))
                        sys.stderr.write(f"{method_name} ({__name__}.{cls_name}) ... {status}\n")
                    else:
                        sys.stderr.write("E" if e_list else ("F" if f_list else ("s" if s_list else ".")))
                    sys.stderr.flush()
            finally:
                pool.close()
                pool.join()  # bounded: fork pool finishes all finite test methods
    finally:
        tearDownModule()
        unittest.case.doModuleCleanups()
    dt = time.monotonic() - t0
    if not verbose:
        sys.stderr.write("\n")
    for label, entries in (("ERROR", errors), ("FAIL", failures)):
        for test_str, tb in entries:
            sys.stderr.write("=" * 70 + "\n")
            sys.stderr.write(f"{label}: {test_str}\n")
            sys.stderr.write("-" * 70 + "\n")
            sys.stderr.write(tb)
            if not tb.endswith("\n"):
                sys.stderr.write("\n")
    sys.stderr.write("-" * 70 + "\n")
    sys.stderr.write(f"Ran {total_run} tests in {dt:.3f}s\n\n")
    ok = not failures and not errors and not unexpected_successes
    infos = []
    if failures:
        infos.append(f"failures={len(failures)}")
    if errors:
        infos.append(f"errors={len(errors)}")
    if skipped:
        infos.append(f"skipped={len(skipped)}")
    if expected_failures:
        infos.append(f"expected failures={expected_failures}")
    if unexpected_successes:
        infos.append(f"unexpected successes={len(unexpected_successes)}")
    suffix = f" ({', '.join(infos)})" if infos else ""
    sys.stderr.write(("OK" if ok else "FAILED") + suffix + "\n")
    sys.stderr.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and os.environ.get("TEST_CI_STEP_TABLE_SERIAL") != "1"
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and _st_usable_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        raise SystemExit(_run_parallel_main())
    unittest.main()
