#!/usr/bin/env python3
"""Every fat-LTO tree leg on the nightly path takes cmux-need-build-l: a VM of its own, never a one-shot.

On cmux-need-secret-nightly the runner pool hands a queued job to a one-shot runner beside a busy pool VM's slots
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
ARTIFACTS = ROOT / ".github" / "workflows" / "cmux-tui-artifacts.yml"
OWNED_FIRST_CALLERS = ("build-linux", "build", "build-windows", "build-darwin-fallback")
ALL_NIGHTLY_RUNNER_CALLERS = ("build-linux", "build-linux-retry", "build", "build-windows", "build-darwin-fallback")
BUILD_JIT = "cmux-owned-build-x64"
ONE_SHOT_LABEL = "cmux-need-secret-nightly"


def fat_runner_expression() -> str:
    jobs = yaml.load(WORKFLOW.read_text(encoding="utf-8"), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))["jobs"]
    for job in jobs.values():
        for step in job.get("steps", []):
            value = (step.get("env") or {}).get("LINUX_FAT_RUNNER")
            if value:
                return value
    raise AssertionError("LINUX_FAT_RUNNER not found in cmux-tui-build-package.yml")


def fat_runner(*, owner="manaflow-ai", nightly="true", lto="fat", event="push", ref="refs/heads/nightly-next") -> str:
    return route(fat_runner_expression(), {
        "github.repository_owner": owner,
        "inputs.nightly_runner": nightly == "true",
        "inputs.lto": lto,
        "github.event_name": event,
        "github.ref": ref,
    })


def caller_fat_runner(job: str, pools_linux_32: str, variable: str, overflow: str = "", overflow_l: str = "",
                      overflow_xl: str = "") -> str:
    """LINUX_FAT_RUNNER as cmux-tui-artifacts.yml's JOB calls the build: its linux_fat_runner input, then plan-build.

    OVERFLOW and OVERFLOW_L are vars.CI_OVERFLOW_LINUX and vars.CI_OVERFLOW_LINUX_L, which the pool writer sets once the
    owned Linux pool serves past its bound."""
    jobs = yaml.load(ARTIFACTS.read_text(encoding="utf-8"), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))["jobs"]
    given = route(jobs[job]["with"].get("linux_fat_runner", "${{ '' }}"), {
        "vars.RUNNER_POOLS.linux_32": pools_linux_32,
        "vars.CI_OVERFLOW_LINUX": overflow, "vars.CI_OVERFLOW_LINUX_L": overflow_l,
        "vars.CI_OVERFLOW_LINUX_XL": overflow_xl,
    })
    return route(fat_runner_expression(), {
        "github.repository_owner": "manaflow-ai", "inputs.nightly_runner": True, "inputs.lto": "fat",
        "github.event_name": "push", "github.ref": "refs/heads/nightly-next",
        "inputs.linux_fat_runner": given, "vars.CMUX_TUI_FAT_RUNNER": variable,
    })


class FatLegsNeverOneShot(unittest.TestCase):
    def test_every_nightly_path_fat_leg_takes_its_own_build_vm(self) -> None:
        for event, ref in itertools.product(("push", "workflow_dispatch"),
                                            ("refs/heads/nightly-next", "refs/heads/feat-cmux-next", "refs/heads/main")):
            with self.subTest(event=event, ref=ref):
                self.assertEqual(fat_runner(event=event, ref=ref), BUILD_JIT)

    def test_rc_and_rc_dry_push_callers_enable_nightly_runner_and_fat_vm(self) -> None:
        # Run 48747983279 (rc/v2.0.0 push, job 149856759841): cmux-tui-artifacts.yml's
        # nightly_runner input omitted rc/** and rc-dry/**, so a push on an RC branch set
        # nightly_runner=false and LINUX_FAT_RUNNER='', sending the shipped fat-LTO musl
        # leg onto a 2.2 GiB elastic cmux-linux runner where the 24 GiB check failed.
        jobs = yaml.load(ARTIFACTS.read_text(encoding="utf-8"), Loader=getattr(yaml, "CBaseLoader", yaml.BaseLoader))["jobs"]
        for job in ALL_NIGHTLY_RUNNER_CALLERS:
            expr = jobs[job]["with"]["nightly_runner"]
            for ref in ("refs/heads/rc/v2.0.0", "refs/heads/rc-dry/intel-check"):
                with self.subTest(job=job, ref=ref):
                    nightly = route(expr, {"github.event_name": "push", "github.ref": ref}).lower() == "true"
                    self.assertTrue(nightly, f"{job} nightly_runner must be true on push to {ref}")
                    self.assertEqual(
                        fat_runner(event="push", ref=ref, nightly="true" if nightly else "false"),
                        BUILD_JIT,
                    )
            with self.subTest(job=job, dispatch="intel"):
                nightly = route(expr, {"github.event_name": "workflow_dispatch",
                                       "github.ref": "refs/heads/feat-cmux-next",
                                       "inputs.rc_dry": "intel"}).lower() == "true"
                self.assertTrue(nightly, f"{job} nightly_runner must be true for Intel dry dispatch")
                self.assertEqual(fat_runner(event="workflow_dispatch", ref="refs/heads/feat-cmux-next",
                                            nightly="true" if nightly else "false"), BUILD_JIT)
            with self.subTest(job=job, ref="refs/heads/lane/other"):
                nightly = route(expr, {"github.event_name": "push", "github.ref": "refs/heads/lane/other"}).lower() == "true"
                self.assertFalse(nightly, f"{job} nightly_runner must stay false on ordinary lane pushes")
                self.assertEqual(fat_runner(event="push", ref="refs/heads/lane/other", nightly="false"), "")


    def test_the_channel_thin_legs_keep_their_build_vm(self) -> None:
        self.assertEqual(fat_runner(nightly="false", lto="thin", ref="refs/heads/feat-cmux-next"), BUILD_JIT)

    def test_off_the_nightly_path_a_leg_keeps_its_pool(self) -> None:
        self.assertEqual(fat_runner(nightly="false"), "")
        self.assertEqual(fat_runner(owner="someone-else"), "")

    def test_our_own_servers_come_before_a_hand_set_overflow_variable(self) -> None:
        # Leo: "DO NOT ... PUT NAMESPACE ABOVE OUR OWN DEDICATED SERVERS EVERY TIME". vars.CMUX_TUI_FAT_RUNNER named
        # Blacksmith while the pool writer said our fleet had room, and the fat legs queued there.
        for job in OWNED_FIRST_CALLERS:
            with self.subTest(job=job):
                self.assertEqual(caller_fat_runner(job, "cmux-fleet-linux-x64", "blacksmith-32vcpu-ubuntu-2404"),
                                 BUILD_JIT)

    def test_a_full_fleet_leaves_the_legs_to_the_variable(self) -> None:
        for job in OWNED_FIRST_CALLERS:
            with self.subTest(job=job):
                self.assertEqual(caller_fat_runner(job, "blacksmith-32vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404"),
                                 "blacksmith-32vcpu-ubuntu-2404")

    def test_the_retry_leaves_the_owned_pool_it_may_have_failed_on(self) -> None:
        self.assertEqual(caller_fat_runner("build-linux-retry", "cmux-fleet-linux-x64", "blacksmith-32vcpu-ubuntu-2404"),
                         "blacksmith-32vcpu-ubuntu-2404")

    def test_a_saturated_owned_pool_sends_the_fat_legs_to_namespace_then_blacksmith(self) -> None:
        # Nightly 48409134344 (nightly-next 5a0083de, 2026-12-09) timed out at "Bundle the cmux-tui client": its tree's
        # aarch64-apple-darwin leg sat on cmux-owned-build-x64 from 21:30Z with no runner while the owned pool ran
        # 79/79 busy with 312 jobs queued and the pool writer had already set CI_OVERFLOW_LINUX. The next tree's three
        # legs (run 48418834045) queued 60+ min there too. Owned first, then Namespace, then Blacksmith, bounded by the
        # writer's overflow signal.
        namespace, blacksmith = "nscloud-ubuntu-24.04-amd64-16x64", "blacksmith-32vcpu-ubuntu-2404"
        for job in ("build-linux", "build", "build-windows"):
            with self.subTest(job=job):
                self.assertEqual(caller_fat_runner(job, "cmux-fleet-linux-x64", blacksmith), BUILD_JIT)
                self.assertEqual(caller_fat_runner(job, "cmux-fleet-linux-x64", blacksmith,
                                                   "nscloud-ubuntu-24.04-amd64-4x8", namespace), namespace)
                self.assertEqual(caller_fat_runner(job, "cmux-fleet-linux-x64", blacksmith,
                                                   "nscloud-ubuntu-24.04-amd64-4x8", ""), blacksmith)

    def test_a_stalled_blacksmith_sends_the_fat_legs_where_the_xl_switch_points(self) -> None:
        # rc/v2.0.0 2e97f08bd445, 2026-12-14: the RC nightly (run 49401538246) failed at "Bundle the cmux-tui client"
        # because its tree's four fat legs (cmux-tui artifacts run 49401538525) sat 80+ min on
        # blacksmith-32vcpu-ubuntu-2404 while Blacksmith's 16 and 32 vCPU sizes stalled and Namespace sat idle. The
        # overflow switch had moved CI_OVERFLOW_LINUX_XL to Namespace's 32x64, but the legs read only
        # CMUX_TUI_FAT_RUNNER (no CI_OVERFLOW_LINUX yet) or CI_OVERFLOW_LINUX_L, which the switch keeps on Blacksmith
        # while the whole 16 vCPU stream would not fit Namespace. The fat legs are 32 vCPU jobs: they follow XL.
        namespace_xl, blacksmith_16 = "nscloud-ubuntu-24.04-amd64-32x64", "blacksmith-16vcpu-ubuntu-2404"
        blacksmith_32 = "blacksmith-32vcpu-ubuntu-2404"
        for job in OWNED_FIRST_CALLERS:
            with self.subTest(job=job, overflow="off"):
                self.assertEqual(caller_fat_runner(job, blacksmith_32, blacksmith_32, "", blacksmith_16, namespace_xl),
                                 namespace_xl)
            with self.subTest(job=job, overflow="on"):
                self.assertEqual(caller_fat_runner(job, "cmux-fleet-linux-x64", blacksmith_32,
                                                   "blacksmith-4vcpu-ubuntu-2404", blacksmith_16, namespace_xl),
                                 namespace_xl)
            with self.subTest(job=job, owned="room"):
                self.assertEqual(caller_fat_runner(job, "cmux-fleet-linux-x64", blacksmith_32, "", blacksmith_16,
                                                   namespace_xl), BUILD_JIT)

    def test_no_attempt_one_tree_leg_names_the_one_shot_label(self) -> None:
        self.assertNotIn(ONE_SHOT_LABEL, fat_runner_expression())


if __name__ == "__main__":
    unittest.main()
