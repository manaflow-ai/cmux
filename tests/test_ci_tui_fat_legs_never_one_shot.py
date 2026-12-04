#!/usr/bin/env python3
"""Every fat-LTO tree leg on the nightly path takes cmux-gcp-build-jit-x64: a VM of its own, never a one-shot.

On cmux-gcp-nightly-jit-x64 the runner pool hands a queued job to a one-shot runner beside a busy pool VM's slots
when no nj VM is spare. cmux-tui-artifacts run 46250330728 (nightly-next 6e5f123e, 2026-11-29) built x86_64 musl's
cargo group 1 in 2329 s on cmux-oneshot-w1c-0232 against 1503 s for aarch64 musl on its own nj VM, and the
aarch64-apple-darwin cross leg was still building 70 min in on cmux-oneshot-c1a-0179. The NIGHTLY signer waits on that
tree (nightly-next trees took 77-117 min, 9 runs 05:23-09:54Z). cmuxterm-hq runner_pool.py keeps BUILD_JIT_LABEL in
NO_ONESHOT_LABELS at the nightly's demand priority; the Cloud machine channel's thin legs moved there first (#67036).
"""
from __future__ import annotations

import itertools
import sys
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
from test_ci_tui_routes_avoid_nightly_label import route  # noqa: E402

WORKFLOW = ROOT / ".github" / "workflows" / "cmux-tui-build-package.yml"
ARTIFACTS = WORKFLOW.with_name("cmux-tui-artifacts.yml")
BUILD_JIT = "cmux-owned-build-x64"
NIGHTLY_COMPILER = "cmux-owned-build-x64-64vcpu"
ONE_SHOT_LABEL = "cmux-gcp-nightly-jit-x64"


def fat_runner_expression() -> str:
    jobs = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]
    for job in jobs.values():
        for step in job.get("steps", []):
            value = (step.get("env") or {}).get("LINUX_FAT_RUNNER")
            if value:
                return value
    raise AssertionError("LINUX_FAT_RUNNER not found in cmux-tui-build-package.yml")


def fat_runner(*, owner="manaflow-ai", nightly="true", lto="fat", event="push", ref="refs/heads/nightly-next",
               label="", variable="") -> str:
    return route(fat_runner_expression(), {
        "github.repository_owner": owner,
        "inputs.nightly_runner": nightly == "true",
        "inputs.lto": lto,
        "github.event_name": event,
        "github.ref": ref,
        "inputs.linux_fat_runner": label,
        "vars.CMUX_TUI_FAT_RUNNER": variable,
    })


class FatLegsNeverOneShot(unittest.TestCase):
    def test_every_nightly_path_fat_leg_takes_its_own_build_vm(self) -> None:
        for event, ref in itertools.product(("push", "workflow_dispatch"),
                                            ("refs/heads/nightly-next", "refs/heads/feat-cmux-next", "refs/heads/main")):
            with self.subTest(event=event, ref=ref):
                self.assertEqual(fat_runner(event=event, ref=ref), BUILD_JIT)

    def test_the_channel_thin_legs_keep_their_build_vm(self) -> None:
        self.assertEqual(fat_runner(nightly="false", lto="thin", ref="refs/heads/feat-cmux-next"), BUILD_JIT)

    def test_off_the_nightly_path_a_leg_keeps_its_pool(self) -> None:
        self.assertEqual(fat_runner(nightly="false"), "")
        self.assertEqual(fat_runner(owner="someone-else"), "")

    def test_no_attempt_one_tree_leg_names_the_one_shot_label(self) -> None:
        self.assertNotIn(ONE_SHOT_LABEL, fat_runner_expression())

    def test_nightly_publish_candidates_route_every_compiler_call(self) -> None:
        jobs = yaml.load(ARTIFACTS.read_text(encoding="utf-8"), Loader=yaml.BaseLoader)["jobs"]
        selector = jobs["tree-preflight"]["outputs"]["nightly_build_runner"]
        unix_calls = {name: job for name, job in jobs.items()
                      if job.get("uses", "").endswith("/cmux-tui-build-package.yml") and name != "build-windows"}
        self.assertTrue({"build", "build-linux", "build-linux-retry", "build-darwin-fallback"} <= unix_calls.keys())
        for name, job in unix_calls.items():
            self.assertEqual(job["with"]["linux_fat_runner"], "${{ needs.tree-preflight.outputs.nightly_build_runner }}", name)
        for event, ref, repo in itertools.product(
            ("push", "workflow_dispatch", "pull_request"),
            ("feat-cmux-next", "nightly-next", "main", "release-next", "lane/example"),
            ("manaflow-ai/cmux", "someone/cmux"),
        ):
            with self.subTest(event=event, ref=ref, repo=repo):
                ctx = {"github.repository": repo, "github.event_name": event, "github.ref": f"refs/heads/{ref}"}
                label = route(selector, {**ctx, "vars.CMUX_TUI_NIGHTLY_COMPILER_RUNNER": NIGHTLY_COMPILER})
                unset = route(selector, {**ctx, "vars.CMUX_TUI_NIGHTLY_COMPILER_RUNNER": ""})
                # Unset, no leg names a label nothing may serve: the build package's owned default takes it.
                self.assertFalse(unset)
                self.assertEqual(fat_runner(label=unset, variable=""), BUILD_JIT)
                if repo == "manaflow-ai/cmux" and event != "pull_request" and ref in ("feat-cmux-next", "nightly-next"):
                    self.assertEqual(label, NIGHTLY_COMPILER)
                    self.assertEqual(fat_runner(label=label, variable=BUILD_JIT), NIGHTLY_COMPILER)
                else:
                    self.assertFalse(label)


if __name__ == "__main__":
    unittest.main()
