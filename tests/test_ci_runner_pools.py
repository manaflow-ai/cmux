#!/usr/bin/env python3
"""scripts/ci/runner_pools.py keeps RUNNER_POOLS on a live member of every declared pool."""

from __future__ import annotations

import contextlib
import copy
import datetime as dt
import io
import json
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import runner_label_policy  # noqa: E402
import runner_pools  # noqa: E402

# The queue janitor's macos-pool-load snapshot as main's janitor wrote it at 22:53Z on 2026-10-28
# (runner names and warm state dropped). Its starved and unserved are empty: they describe owned
# glaeda-* labels, never pool members.
# CI_CLOUD_OVERFLOW_SAVED as the switch wrote it at 04:23Z on 2026-11-01 (trimmed): only macOS variables.
MACOS_ONLY_RECORD = json.dumps({"changed": {"MACOS_RUNNER_PR": {"after": "glaeda-std-xcode-26.6",
                                                                "before": "blacksmith-6vcpu-macos-26"}},
                                "since": "2026-11-01T04:23:40Z"})
SWITCHED_LINUX = json.dumps({"changed": {"LINUX_RUNNER": {"after": "blacksmith-16vcpu-ubuntu-2404",
                                                          "before": "blacksmith-32vcpu-ubuntu-2404"}}})
RECORDED = json.loads((ROOT / "tests/fixtures/runner-pools/macos-pool-load-2026-10-28T2253Z.json").read_text())
SNAPSHOT_AT = dt.datetime(2026, 10, 28, 22, 53, 37, tzinfo=dt.timezone.utc)
NOW = SNAPSHOT_AT + dt.timedelta(minutes=2)
POOLS = {
    "linux": {"why": "x", "members": ["blacksmith-32vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404"]},
    "macos_26": {"why": "x", "members": ["blacksmith-6vcpu-macos-26", "blacksmith-12vcpu-macos-26"]},
    "macos_26_large": {"why": "x", "members": ["blacksmith-12vcpu-macos-26", "blacksmith-6vcpu-macos-26"]},
}


def blacksmith_failover_pools(path=runner_pools.RUNNERS, env=None):
    """The declared pools without their owned GCP lead and Freestyle rung (runner_pools.owned_prefix()): the
    Blacksmith-to-Blacksmith failover the tests below exercise, as it runs once the owned members are full."""
    pools = REAL_LOAD_POOLS(path, env)
    for spec in pools.values():
        if spec.get("members"):
            spec["members"] = spec["members"][len(runner_pools.owned_prefix(spec["members"])):]
    return pools


REAL_LOAD_POOLS = runner_pools.load_pools


class BlacksmithFailover:
    """Mixin: runner_pools.main() and load_pools() read blacksmith_failover_pools()."""

    def setUp(self) -> None:
        super().setUp()
        runner_pools.load_pools = blacksmith_failover_pools
        self.addCleanup(setattr, runner_pools, "load_pools", REAL_LOAD_POOLS)


def fresh_snapshot(now):
    """A complete janitor snapshot from a minute before NOW that saw no Linux start: beside it a probe's stall
    counts (label_evidence())."""
    snapshot = dict(copy.deepcopy(RECORDED), generated_at=runner_pools.iso(now - dt.timedelta(minutes=1)), label_started={})
    # The roster read saw a runner on every sized owned label (a pool moves only onto a label with a runner count).
    snapshot.setdefault("owned_runners", {"read_at": snapshot["generated_at"], "labels": {
        f"cmux-linux-{n}vcpu": {"online": 1, "busy": 0, "idle": 1} for n in (2, 4, 8, 16)}})
    return snapshot


def health(labels, checked=NOW):
    # Exactly what the overflow switch writes to CI_CLOUD_LABEL_HEALTH (cloud_overflow_switch.label_health()).
    import cloud_overflow_switch as switch
    stalled = [label for label, state in labels.items() if state == "stalled"]
    return switch.label_health(list(labels), stalled, checked=runner_pools.iso(checked),
                               run="https://github.com/x/y/actions/runs/1", minutes=5)


class Declared(unittest.TestCase):
    def test_the_declared_pools_are_valid(self) -> None:
        self.assertEqual(runner_pools.spec_problems(runner_pools.load_pools()), [])

    def test_the_linux_pool_is_the_runner_set(self) -> None:
        # Leo, 2026-10-28: "just pin the set of the shit that isn't hilariously slow".
        # Smallest first: Blacksmith caps vCPUs at once, so the live member is the small size (2026-11-01).
        # Leo, 2026-11-21: "i just am like fundamentally opposed to paying for ci when i exist": the owned GCP
        # pool leads. Leo, 2026-11-19: "We still keep Blacksmith sometimes, but stop fucking relying on it. [...] We
        # could use Freestyle": a full GCP pool overflows to Freestyle, and Blacksmith only after it.
        self.assertEqual(runner_pools.load_pools()["linux"]["members"],
                         ["cmux-fleet-linux-x64", "cmux-freestyle-linux-x64", "blacksmith-4vcpu-ubuntu-2404",
                          "cmux-linux-4vcpu", "blacksmith-16vcpu-ubuntu-2404", "cmux-linux-16vcpu",
                          "nscloud-ubuntu-24.04-amd64-4x16", "nscloud-ubuntu-24.04-amd64-16x64"])

    def test_a_dead_macos_15_label_moves_its_pool_to_macos_26(self) -> None:
        # 2026-11-28 ~12:50-14:35Z blacksmith-6vcpu-macos-15 started nothing for 104+ min (9-10 queued, oldest 99 min)
        # while blacksmith-6vcpu-macos-26 ran 16; with one member the pool could not move. Owned Macs never join:
        # fork pull request code reads this pool.
        pools = runner_pools.load_pools()
        self.assertEqual(runner_pools.members(pools["macos_15"]),
                         ["blacksmith-6vcpu-macos-15", "blacksmith-6vcpu-macos-26"])
        live, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW)
        self.assertEqual(live["macos_15"], "blacksmith-6vcpu-macos-15")
        dead, lines = runner_pools.reconcile({}, pools, dead_now={"blacksmith-6vcpu-macos-15"}, served_now=(), now=NOW)
        self.assertEqual(dead["macos_15"], "blacksmith-6vcpu-macos-26")
        self.assertTrue(any("pools.macos_15:" in line and "blacksmith-6vcpu-macos-26" in line for line in lines), lines)

    def test_a_bounded_pool_reader_accepts_every_member_it_can_run_on(self) -> None:
        # main's readers bound the pool value with contains(fromJSON('[labels]'), pool) so a hand-set variable cannot
        # send a job elsewhere. A list missing a member turns that member's failover back into the dead label
        # (2026-11-28: every macos_15 reader listed only blacksmith-6vcpu-macos-15). A job that cannot run on a member
        # is named here with its reason.
        import re
        narrower = {
            # The SwiftPM manifest seeder pins the macOS 15 Xcode, which the macOS 26 image does not carry; its fork
            # branch is macos-15 too.
            ("seed-swiftpm-manifests.yml", "macos_15"): {"blacksmith-6vcpu-macos-15"},
        }
        pools = runner_pools.load_pools()
        bounded = re.compile(r"contains\(fromJSON\('(\[[^']*\])'\), fromJSON\(vars\.RUNNER_POOLS(?: \|\| '\{\}')?\)\.(\w+)\)")
        seen = 0
        for path in sorted((ROOT / ".github/workflows").glob("*.yml")):
            for listed, name in bounded.findall(path.read_text()):
                if name not in pools:
                    continue
                if name != "macos_15":
                    continue  # other pools' readers bound to sizes beside their members (ios-e2e's 12 vCPU)
                listed = set(json.loads(listed))
                seen += 1
                want = narrower.get((path.name, name), set(runner_pools.members(pools[name])))
                self.assertEqual(listed, want, f"{path.name}: pools.{name}")
        self.assertGreater(seen, 0)

    def test_every_blacksmith_linux_size_has_its_own_pool(self) -> None:
        # Leo, 2026-10-28: "Where the f***ing are the generalized solution to all these problems that these
        # incessant pins?" A job measured at one size reads that size's pool, so a stalled size moves by declaration.
        pools = runner_pools.load_pools()
        for size, name in ((2, "linux_2"), (4, "linux_4"), (8, "linux_8"), (16, "linux_16"), (32, "linux_32")):
            with self.subTest(pool=name):
                listed = runner_pools.members(pools[name])
                if pools[name].get("ephemeral_only"):
                    self.assertFalse(runner_pools.owned_gcp(listed[0]))
                else:
                    self.assertEqual(listed[0], "cmux-fleet-linux-x64")
                    # Freestyle VMs have 8 vCPU: only the pools whose jobs fit there list the rung.
                    self.assertEqual(listed[1] == "cmux-freestyle-linux-x64", size <= 8, name)
                    listed = listed[len(runner_pools.owned_prefix(listed)):]
                self.assertEqual(listed[0], f"blacksmith-{size}vcpu-ubuntu-2404")
                self.assertGreater(len(listed), 1, f"{name} needs a member to fail over to")

    def test_every_bounded_selector_accepts_every_linux_member(self) -> None:
        # Review of #30340: a member a bounded selector refuses (contains([...], vars.LINUX_RUNNER) && ... || '<4 vCPU>')
        # sends its readers back to the stalled size when the pool steps onto it.
        selector = re.compile(r"contains\(fromJSON\('(\[[^']*\])'\), (?:vars\.LINUX_RUNNER|fromJSON\(vars\.RUNNER_POOLS[^)]*\)\.linux)\)"
                              r" && (?:vars\.LINUX_RUNNER|fromJSON\(vars\.RUNNER_POOLS[^)]*\)\.linux) \|\| '(blacksmith-4vcpu-ubuntu-2404)'")
        members = [m for m in runner_pools.load_pools()["linux"]["members"] if not runner_pools.owned_lead(m)]
        found = 0
        for workflow in sorted((ROOT / ".github/workflows").glob("*.y*ml")):
            for match in selector.finditer(workflow.read_text(encoding="utf-8")):
                found += 1
                with self.subTest(workflow=workflow.name):
                    self.assertLessEqual(set(members), set(json.loads(match.group(1))))
        # found may be 0: main's bounded selectors were written out as the label they resolved to (2026-11-24).

    def test_pools_only_name_approved_runner_kinds(self) -> None:
        # A job reading a pool, a fork's pull request included, never lands on an owned Mac:
        # those come only through a picker. The one owned exception is ephemeral too: a named owned Linux VM
        # label (one job per fresh VM clone) as a pool's first member.
        for name, spec in runner_pools.load_pools().items():
            for index, label in enumerate(runner_pools.members(spec)):
                with self.subTest(pool=name, label=label):
                    if index == 0 and runner_pools.owned_ephemeral(label):
                        continue
                    # The persistent GCP pool (cmux-fleet-linux-x64) leads only pools no fork or write-token
                    # job needs fresh: those are ephemeral_only (spec_problems()).
                    if index == 0 and runner_pools.owned_gcp(label) and not spec.get("ephemeral_only"):
                        continue
                    # So does the Freestyle rung right after it (one VM per job; never a fork's run).
                    if index == 1 and runner_pools.owned_freestyle(label) and not spec.get("ephemeral_only"):
                        continue
                    if not spec.get("ephemeral_only") and runner_pools.TIER_LINUX.fullmatch(label):
                        continue
                    self.assertRegex(label, runner_pools.HOSTED if spec.get("hosted") else runner_pools.EPHEMERAL)

    def test_a_size_tier_cannot_serve_an_ephemeral_only_pool(self) -> None:
        spec = runner_pools.load_pools()["linux_4"]
        tier = "cmux-linux-4vcpu"
        spec["members"].insert(1, tier)
        self.assertEqual(runner_pools.spec_problems({"linux_4": spec}), [
            f"pools.linux_4: {tier} identifies a size; an ephemeral_only pool's jobs need a fresh machine",
        ])
        self.assertIn(tier, runner_pools.load_pools()["linux"]["members"])

    def test_the_owned_linux_vm_pool_leads_with_the_fleet_and_overflows_to_blacksmith(self) -> None:
        # Leo, 2026-11-19: "dont we have linux vms set up on everybody yet? we shuold" ... "on the fleet".
        pools = runner_pools.load_pools()
        self.assertEqual(runner_pools.members(pools["linux_owned_small"]),
                         ["glaeda-linux-arm64", "blacksmith-2vcpu-ubuntu-2404", "cmux-linux-2vcpu",
                          "blacksmith-4vcpu-ubuntu-2404", "cmux-linux-4vcpu"])
        # Never in the pool LINUX_RUNNER mirrors: about 140 workflows read it, x64-only jobs among them.
        for name in runner_pools.MIRRORS.values():
            self.assertFalse(any(runner_pools.owned_ephemeral(label) for label in runner_pools.members(pools[name])))

    def test_linux_runner_may_name_the_persistent_pool_but_nothing_else_outside_its_pool(self) -> None:
        # The persistent pool serves every x64 Linux label (Leo, 2026-11-21 00:38Z: "just... accept all labels"),
        # so nothing waits on it; it stays out of pools.linux, so the writer never routes the pool's readers there.
        pools = runner_pools.load_pools()
        for label in sorted(runner_pools.PERSISTENT_LINUX_POOL_LABELS):
            with self.subTest(label=label):
                self.assertEqual(runner_pools.mirror_problems({"LINUX_RUNNER": label}, pools, record=None), [])
                # The owned GCP label (OWNED_GCP_LINUX) leads pools.linux by design and overflows when full
                # (#49556); every other persistent label stays out.
                if not runner_pools.owned_gcp(label):
                    self.assertNotIn(label, runner_pools.members(pools["linux"]))
        self.assertTrue(runner_pools.mirror_problems({"LINUX_RUNNER": "glaeda-linux-arm64"}, pools, record=None))

    def test_an_owned_linux_vm_label_may_only_lead_a_pool_with_blacksmith_after_it(self) -> None:
        good = {"a": {"why": "x", "members": ["glaeda-linux-arm64", "blacksmith-2vcpu-ubuntu-2404"]}}
        self.assertEqual(runner_pools.spec_problems(good), [])
        bad = {
            # Alone: nothing to overflow to when the few VMs are taken.
            "alone": {"why": "x", "members": ["glaeda-linux-arm64"]},
            # After a Blacksmith member: a failover onto a handful of VMs.
            "second": {"why": "x", "members": ["blacksmith-2vcpu-ubuntu-2404", "glaeda-linux-arm64"]},
            # Followed only by another owned label.
            "owned_only": {"why": "x", "members": ["glaeda-linux-arm64", "glaeda-std-xcode-26.6"]},
            # A label that only looks like one: owned labels are named, never matched by pattern.
            "lookalike": {"why": "x", "members": ["glaeda-linux-x64", "blacksmith-2vcpu-ubuntu-2404"]},
        }
        found = "\n".join(runner_pools.spec_problems(bad))
        for name in bad:
            self.assertIn(f"pools.{name}:", found)

    def test_the_outage_override_never_takes_an_owned_linux_vm_as_x64(self) -> None:
        pools = runner_pools.load_pools(env={runner_pools.HOSTED_OVERRIDE: "ubuntu-24.04"})
        spec = pools["linux_owned_small"]
        # The hosted outage override stands in for Blacksmith x64 pools only; this pool keeps its members.
        self.assertFalse(spec.get("hosted"))
        self.assertEqual(runner_pools.members(spec)[0], "glaeda-linux-arm64")
        # A pool never names a label outside its declared members, owned Linux VM included.
        self.assertEqual(runner_pools.allowed(spec, pools), runner_pools.members(spec))

    def test_spec_problems_refuse_owned_hosted_and_unknown_labels(self) -> None:
        bad = {
            "a": {"why": "x", "members": ["glaeda-std-xcode-26.6"]},
            "b": {"why": "x", "members": ["ubuntu-24.04"]},
            "c": {"why": "x", "hosted": True, "members": ["ubuntu-24.04"]},
            "d": {"why": "x", "members": ["some-host"]},
            "E": {"why": "x", "members": ["blacksmith-32vcpu-ubuntu-2404"]},
            "f": {"members": ["blacksmith-32vcpu-ubuntu-2404"]},
        }
        found = "\n".join(runner_pools.spec_problems(bad))
        for name in ("pools.a", "pools.b", "pools.c", "pools.d", "pools.E", "pools.f"):
            self.assertIn(name, found)

    def test_the_reconciler_runs_in_the_overflow_watch_with_the_switch_token(self) -> None:
        # No new credential: the token the overflow switch already mints writes RUNNER_POOLS.
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-cloud-overflow-probe.yml").read_text())
        steps = workflow["jobs"]["watch"]["steps"]
        [step] = [s for s in steps if s.get("id") == "pools"]
        self.assertEqual(step["env"]["SWITCH_TOKEN"], "${{ steps.switch-token.outputs.token }}")
        self.assertEqual(step["env"]["RUNNER_POOLS"], "${{ vars.RUNNER_POOLS }}")
        self.assertIn("always()", str(step.get("if")))
        names = [s.get("name") for s in steps]
        self.assertLess(names.index(step["name"]), names.index("End this run's stuck probe"))

    def test_the_reconciler_reads_as_cmux_bot_not_the_shared_workflow_token(self) -> None:
        # Its GH_TOKEN only reads (queue sample, pool snapshot artifact): cmux-bot's read-only token, minted
        # earlier in the same job, keeps those reads off the repository GITHUB_TOKEN pool every workflow shares.
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-cloud-overflow-probe.yml").read_text())
        steps = workflow["jobs"]["watch"]["steps"]
        [step] = [s for s in steps if s.get("id") == "pools"]
        [mint] = [s for s in steps if s.get("id") == "cmux-bot-token"]
        self.assertEqual(mint["with"]["permission-actions"], "read")
        self.assertEqual(step["env"]["GH_TOKEN"], "${{ steps.cmux-bot-token.outputs.token || github.token }}")
        self.assertNotIn("GLAEDA_ROUTE", step["env"]["GH_TOKEN"])
        names = [s.get("name") for s in steps]
        self.assertLess(names.index(mint["name"]), names.index(step["name"]))

    def test_the_watch_runs_main_policy_alone_with_no_pinned_spill(self) -> None:
        # cmux#75635 deleted linux_pool_spill.py as a dead picker, yet this workflow kept checking it out from a pinned
        # old commit. That spill moved linux_16 onto cmux-linux-16vcpu, a declared label no runner carries (a label
        # with nothing queued always "had room"), so jobs sat queued. Main's runner_pools.py is the only writer.
        text = (ROOT / ".github/workflows/ci-cloud-overflow-probe.yml").read_text()
        for gone in ("spill-tooling", "SPILL_TOOLING", "linux_pool_spill", ".runner-pool-tooling"):
            self.assertNotIn(gone, text)
        workflow = yaml.safe_load(text)
        steps = workflow["jobs"]["watch"]["steps"]
        self.assertEqual([s for s in steps if s.get("id") == "spill-tooling"], [])
        [step] = [s for s in steps if s.get("id") == "pools"]
        self.assertEqual(step["run"].strip(), "python3 scripts/ci/runner_pools.py")
        # The admission verdict's inputs still reach main's pass, read-only.
        self.assertEqual(step["env"]["RUNNER_ADMISSION_CONTROLLER"], "${{ vars.RUNNER_ADMISSION_CONTROLLER }}")
        self.assertEqual(step["env"]["CI_OWNED_POOL_SLOTS"], "${{ vars.CI_OWNED_POOL_SLOTS }}")

    def test_a_leftover_spill_record_is_dropped_so_the_pool_returns_to_a_live_member(self) -> None:
        # The retired spill left `_spill` {linux_16: from blacksmith-16vcpu, to cmux-linux-16vcpu} in RUNNER_POOLS.
        raw = json.dumps({"linux_16": "cmux-linux-16vcpu",
                          "_spill": {"linux_16": {"from": "blacksmith-16vcpu-ubuntu-2404",
                                                  "to": "cmux-linux-16vcpu", "since": "2026-12-14T18:26:50Z",
                                                  "running": 32}}})
        value, _ = runner_pools.parse_value(raw, runner_pools.load_pools())
        self.assertNotIn("_spill", value)

    def test_the_fast_watch_pass_runs_main_policy_only(self) -> None:
        with mock.patch.object(subprocess, "run", return_value=mock.Mock(returncode=0)) as run:
            code = runner_pools.run_full_pass({"SPILL_TOOLING": "/tmp/x/linux_pool_spill.py"}, "{}")
        calls = run.call_args_list
        self.assertEqual(code, 0)
        [call] = calls
        cmd = call.args[0]
        self.assertEqual(Path(cmd[1]).name, "runner_pools.py")
        self.assertEqual(len(cmd), 2)

    def test_hosted_light_rescue_runs_without_the_overflow_probe(self) -> None:
        # A queued probe must not hold the recovery that moves other queued light jobs.
        path = ROOT / ".github/workflows/ci-hosted-light-rescue.yml"
        self.assertTrue(path.is_file(), "hosted light rescue needs an independent scheduler")
        workflow = yaml.safe_load(path.read_text())
        events = workflow.get("on", workflow.get(True))
        self.assertEqual(events["schedule"], [{"cron": "*/5 * * * *"}])
        self.assertNotEqual(workflow["concurrency"]["group"], "ci-cloud-overflow-probe")
        self.assertFalse(workflow["concurrency"]["cancel-in-progress"])
        rescue = workflow["jobs"]["rescue"]
        self.assertNotIn("needs", rescue)
        self.assertEqual(rescue["permissions"], {"actions": "write", "contents": "read"})
        self.assertNotIn("secrets.", path.read_text())
        self.assertNotIn("CI_LIGHT_LANE_RUNNER", rescue["runs-on"])
        self.assertNotIn("CI_SIDE_LANE_RUNNER", rescue["runs-on"])
        # The reserved queue one-job JIT label its switches resolved to, written out (2026-11-24).
        self.assertEqual(rescue["runs-on"],
                         "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-24.04' || 'cmux-need-gate-queue' }}")
        self.assertIn("ephemeral-required", path.read_text())
        self.assertEqual(rescue["steps"][0]["with"]["ref"], "refs/heads/main")
        self.assertTrue((ROOT / "scripts/ci/hosted_light_rescue.py").is_file())
        old = yaml.safe_load((ROOT / ".github/workflows/ci-cloud-overflow-probe.yml").read_text())
        self.assertNotIn("hosted_light_rescue.py", str(old["jobs"]))

    def test_the_independent_schedule_only_wakes_the_single_sweeper(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-hosted-light-rescue.yml").read_text())
        steps = workflow["jobs"]["rescue"]["steps"]
        [step] = [s for s in steps if "hosted_light_rescue.py" in str(s.get("run", ""))]
        self.assertIn("python3 scripts/ci/hosted_light_rescue.py", step["run"])
        self.assertEqual(step["env"]["GH_TOKEN"], "${{ github.token }}")
        self.assertIn("--wake-sweeper", step["run"])
        self.assertNotIn("--runners", step["run"])
        self.assertNotIn(".rescue-workflows", str(steps))

    def test_a_failed_optional_policy_checkout_does_not_stop_the_primary_sweep(self) -> None:
        doc = yaml.safe_load((ROOT / ".github/workflows/ci-owned-pool-rescue.yml").read_text())
        steps = doc["jobs"]["rescue"]["steps"]
        [policy] = [s for s in steps if s.get("with", {}).get("path") == ".rescue-workflows"]
        # Actions skips subsequent ordinary steps after a fatal action failure. This optional
        # checkout must clear that failure so the existing owned-pool sweeper can still start.
        self.assertTrue(policy.get("continue-on-error"))
        self.assertLessEqual(policy.get("timeout-minutes", 360), 2)
        [watch] = [s for s in steps if "owned_pool_rescue.py" in str(s.get("run", ""))]
        self.assertLess(steps.index(policy), steps.index(watch))

    def test_the_minute_sweeper_isolates_light_rescue_from_the_routing_app(self) -> None:
        doc = yaml.safe_load((ROOT / ".github/workflows/ci-owned-pool-rescue.yml").read_text())
        [step] = [s for s in doc["jobs"]["rescue"]["steps"] if "owned_pool_rescue.py" in str(s.get("run", ""))]
        # cmux-bot first (its own installation pool), the workflow token as fallback; never the routing App.
        self.assertEqual(step["env"]["HOSTED_LIGHT_TOKEN"], "${{ steps.cmux-bot-token.outputs.token || github.token }}")
        self.assertEqual(step["env"]["HOSTED_LIGHT_FALLBACK_TOKEN"], "${{ github.token }}")
        self.assertNotIn("GLAEDA_ROUTE", str(step["env"]["HOSTED_LIGHT_TOKEN"]))
        self.assertEqual(step["env"]["HOSTED_LIGHT_DISABLED"], "${{ vars.CI_HOSTED_LIGHT_RESCUE_DISABLED }}")
        self.assertEqual(step["env"]["HOSTED_LIGHT_POLICY"], ".rescue-workflows/.github")


class Evidence(unittest.TestCase):
    def test_it_reads_the_variable_the_switch_writes(self) -> None:
        import cloud_overflow_switch as switch
        self.assertEqual(runner_pools.HEALTH_VARIABLE, switch.HEALTH_VARIABLE)
        # The switch probes every Blacksmith member of the linux pool, so each one has health of its own; its
        # Namespace members are health-only (HEALTH_LABELS) and never decide Blacksmith overflow.
        self.assertEqual(set(switch.PROBE_LABELS),
                         {m for m in runner_pools.load_pools()["linux"]["members"]
                          if not runner_pools.owned_lead(m) and not runner_pools.TIER_LINUX.match(m)
                          and not runner_pools.namespace(m)})

    def test_every_routed_x64_linux_label_is_probed(self) -> None:
        # 2026-11-18: linux_16 and linux_32 sat on blacksmith-32vcpu-ubuntu-2404 while it started nothing
        # from about 23:12Z (488 jobs queued, none running, at 01:01Z). The probe asked only for 4 and 16
        # vCPU, and the janitor's snapshot was truncated (2,500 queued runs), so nothing ever said 32 vCPU
        # was dead. Every x64 Linux label a pool can point at, release valve included, has probe health.
        import cloud_overflow_switch as switch
        pools = runner_pools.load_pools()
        reachable = {label for spec in pools.values() for label in runner_pools.allowed(spec, pools)
                     if runner_pools.X64_UBUNTU.match(label) and not runner_pools.TIER_LINUX.match(label)}
        # CI_OVERFLOW_LINUX routes to Namespace 4x8 separately from the typed pools.
        reachable.add("nscloud-ubuntu-24.04-amd64-4x8")
        # A Namespace macOS pool member, if one is added back, has probe health too.
        reachable |= {label for spec in pools.values() for label in runner_pools.allowed(spec, pools)
                      if runner_pools.NAMESPACE_MACOS.match(label)}
        self.assertEqual(set(switch.HEALTH_LABELS), reachable)
        self.assertEqual(switch.HEALTH_LABELS[:len(switch.PROBE_LABELS)], switch.PROBE_LABELS)

    def test_no_macos_pool_member_lacks_the_pinned_xcode(self) -> None:
        # 2026-12-15: cmux#83851 made nscloud-macos-tahoe-arm64-12x28 a member of cmux-need-mac26-12c. Its jobs
        # started, so health read "started" and the writer pointed the pool there, but the image carries Xcode
        # 26.3 at most while scripts/ci/xcode-pins.txt pins macOS 26 to 27.2: every job (the overflow probe's
        # leg on main included, run 49496545215) failed at "Select Xcode" with xcode-pin-missing. Starting is
        # not serving: a macOS member must carry the Xcode its macOS major is pinned to.
        # The newest Xcode each Namespace macOS image carries, as its runner reported it (run 49496545215,
        # job 152375902574). Raise a line only from a job log that shows the newer Xcode installed.
        image_xcode_max = {"tahoe": (26, 3)}
        image_macos_major = {"tahoe": 26}
        pins = {}
        for line in (ROOT / "scripts/ci/xcode-pins.txt").read_text().splitlines():
            fields = line.split("#", 1)[0].split()
            if len(fields) == 2:
                pins[int(fields[0])] = tuple(int(part) for part in fields[1].split("."))
        pools = runner_pools.load_pools()
        unfit = []
        for name, spec in sorted(pools.items()):
            for label in runner_pools.allowed(spec, pools):
                found = re.match(r"^nscloud-macos-([a-z0-9]+)-arm64-", str(label))
                if not found:
                    continue
                release = found.group(1)
                self.assertIn(release, image_xcode_max, f"{name}: {label}: record its image's newest Xcode first")
                pin = pins[image_macos_major[release]]
                if image_xcode_max[release] < pin:
                    unfit.append(f"{name}: {label} carries Xcode {image_xcode_max[release]} < pin {pin}")
        self.assertEqual(unfit, [])

    def test_the_recorded_snapshot_marks_nothing(self) -> None:
        dead, started, _ = runner_pools.label_evidence(None, RECORDED, now=NOW)
        self.assertEqual((dead, started), (set(), set()))

    def owned_linux_snapshot(self, *, queued, running, oldest, started_ago):
        snapshot = copy.deepcopy(RECORDED)
        snapshot["pools"]["glaeda-linux-arm64"] = {"queued": queued, "running": running, "reserved_queued": 0,
                                                   "oldest_queued_minutes": oldest}
        snapshot["label_started"] = {"glaeda-linux-arm64": runner_pools.iso(SNAPSHOT_AT - started_ago)}
        return snapshot

    def test_a_full_owned_linux_vm_label_is_dead_even_while_it_starts_jobs(self) -> None:
        # One VM clone per mini: a job that waited the cutoff there means every VM is taken. The pool overflows to
        # Blacksmith although the VMs keep starting jobs (a Blacksmith label doing that is load, not death).
        snapshot = self.owned_linux_snapshot(queued=6, running=2, oldest=12, started_ago=dt.timedelta(minutes=1))
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertIn("glaeda-linux-arm64", dead)
        self.assertNotIn("glaeda-linux-arm64", started)
        pools = runner_pools.load_pools()
        value, lines = runner_pools.reconcile({}, pools, dead_now=dead, served_now=started, now=NOW,
                                              covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
        self.assertEqual(value["linux_owned_small"], "blacksmith-2vcpu-ubuntu-2404")
        self.assertIn("glaeda-linux-arm64", value[runner_pools.DEAD_KEY])
        # Once its queue no longer waits, its recent start clears the mark and the pool comes back to the fleet.
        later = NOW + dt.timedelta(minutes=10)
        drained = self.owned_linux_snapshot(queued=1, running=2, oldest=1, started_ago=dt.timedelta(minutes=1))
        drained["generated_at"] = runner_pools.iso(later - dt.timedelta(minutes=2))
        drained["label_started"] = {"glaeda-linux-arm64": runner_pools.iso(later - dt.timedelta(minutes=3))}
        dead, started, _ = runner_pools.label_evidence(None, drained, now=later)
        self.assertNotIn("glaeda-linux-arm64", dead)
        self.assertIn("glaeda-linux-arm64", started)
        again, _ = runner_pools.reconcile(value, pools, dead_now=dead, served_now=started, now=later,
                                          covered=runner_pools.evidence_covers(None, drained, pools, now=later))
        self.assertEqual(again["linux_owned_small"], "glaeda-linux-arm64")
        self.assertNotIn("glaeda-linux-arm64", again[runner_pools.DEAD_KEY])

    def test_an_owned_linux_vm_label_no_runner_ever_served_is_passed_over(self) -> None:
        # Coordinator FIRE, 2026-11-22 07:42Z: "RUNNER_POOLS key `linux_owned_small` was set to
        # `glaeda-linux-arm64` at about 07:26Z ... No runner registered for manaflow-ai/cmux carries that label, so
        # every job routed through it sits queued." Nothing queued there, so no stall ever marked it dead.
        pools = runner_pools.load_pools()
        label = "glaeda-linux-arm64"
        self.assertTrue(runner_pools.unproven(label, {}))
        for snapshot in (None, copy.deepcopy(RECORDED)):
            current = {"linux_owned_small": label, runner_pools.DEAD_KEY: {}}
            value, lines = runner_pools.reconcile(
                current, pools, dead_now=set(), served_now=set(), now=NOW,
                covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
            self.assertEqual(value["linux_owned_small"], "blacksmith-2vcpu-ubuntu-2404")
            self.assertNotIn(runner_pools.SERVED_KEY, value)
            self.assertIn(f"pools.linux_owned_small: no runner has ever taken a job on {label}; passed over", lines)
        # The owned GCP label stands registered and is judged by the stall rule, not by this.
        self.assertFalse(runner_pools.unproven("cmux-fleet-linux-x64", {}))
        self.assertFalse(runner_pools.unproven("cmux-freestyle-linux-x64", {}))
        self.assertEqual(value["linux_2"], "cmux-fleet-linux-x64")
        self.assertEqual(value["linux_16"], "cmux-fleet-linux-x64")
        # A start proves it: the pool leads with it again, and the proof survives a pass that sees no start.
        started = self.owned_linux_snapshot(queued=0, running=1, oldest=0, started_ago=dt.timedelta(minutes=1))
        dead, served, _ = runner_pools.label_evidence(None, started, now=NOW)
        proven, lines = runner_pools.reconcile(value, pools, dead_now=dead, served_now=served, now=NOW,
                                               covered=runner_pools.evidence_covers(None, started, pools, now=NOW))
        self.assertEqual(proven["linux_owned_small"], label)
        self.assertEqual(proven[runner_pools.SERVED_KEY], {label: runner_pools.iso(NOW)})
        later = NOW + dt.timedelta(hours=2)
        kept, _ = runner_pools.reconcile(runner_pools.parse_value(runner_pools.render(proven), pools)[0], pools,
                                         dead_now=set(), served_now=set(), now=later)
        self.assertEqual(kept["linux_owned_small"], label)
        # A malformed record is dropped, never crashed on.
        clean, dropped = runner_pools.parse_value(
            '{"_served": {"glaeda-linux-arm64": "soon", "blacksmith-2vcpu-ubuntu-2404": "2026-11-22T07:00:00Z"}}', pools)
        self.assertNotIn(runner_pools.SERVED_KEY, clean)
        self.assertTrue(any(runner_pools.SERVED_KEY in line for line in dropped))

    def test_a_full_owned_gcp_pool_overflows_to_blacksmith_and_comes_back(self) -> None:
        # Leo, 2026-11-21: "i just am like fundamentally opposed to paying for ci when i exist". The x64 pools lead
        # with the persistent GCP pool; Blacksmith takes their jobs only while its oldest queued job has waited
        # the cutoff.
        label = "cmux-fleet-linux-x64"
        snapshot = copy.deepcopy(RECORDED)
        snapshot["pools"][label] = {"queued": 40, "running": 600, "reserved_queued": 0, "oldest_queued_minutes": 12}
        snapshot["label_started"] = {label: runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=1))}
        pools = runner_pools.load_pools()
        fresh, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW)
        for name in ("linux", "linux_2", "linux_8", "linux_16", "linux_32"):
            self.assertEqual(fresh[name], label, name)
        for name in ("linux_4", "promotion"):
            self.assertRegex(fresh[name], runner_pools.EPHEMERAL, name)
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertIn(label, dead)
        value, _ = runner_pools.reconcile(fresh, pools, dead_now=dead, served_now=started, now=NOW,
                                          covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
        # Leo, 2026-11-19: "stop fucking relying on [Blacksmith]. [...] We could use Freestyle": the 8 vCPU pools
        # take the Freestyle rung next; the 16 and 32 vCPU pools, whose jobs do not fit a Freestyle VM, Blacksmith.
        for name in ("linux", "linux_2", "linux_8"):
            self.assertEqual(value[name], "cmux-freestyle-linux-x64", name)
        self.assertEqual(value["linux_16"], "blacksmith-16vcpu-ubuntu-2404")
        # A full Freestyle rung too: Blacksmith takes the overflow.
        rung = "cmux-freestyle-linux-x64"
        snapshot["pools"][rung] = {"queued": 30, "running": 200, "reserved_queued": 0, "oldest_queued_minutes": 12}
        snapshot["label_started"][rung] = runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=1))
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertLessEqual({label, rung}, dead)
        value, _ = runner_pools.reconcile(value, pools, dead_now=dead, served_now=started, now=NOW,
                                          covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
        self.assertEqual(value["linux"], "blacksmith-4vcpu-ubuntu-2404")
        self.assertEqual(value["linux_8"], "blacksmith-8vcpu-ubuntu-2404")
        self.assertEqual(runner_pools.mirror_target({"linux": rung}, pools, "linux"), "blacksmith-4vcpu-ubuntu-2404")
        later = NOW + dt.timedelta(minutes=10)
        drained = copy.deepcopy(RECORDED)
        drained["generated_at"] = runner_pools.iso(later - dt.timedelta(minutes=2))
        drained["pools"][label] = {"queued": 0, "running": 500, "reserved_queued": 0, "oldest_queued_minutes": 0}
        drained["label_started"] = {label: runner_pools.iso(later - dt.timedelta(minutes=3))}
        dead, started, _ = runner_pools.label_evidence(None, drained, now=later)
        again, _ = runner_pools.reconcile(value, pools, dead_now=dead, served_now=started, now=later,
                                          covered=runner_pools.evidence_covers(None, drained, pools, now=later))
        self.assertEqual(again["linux"], label)
        self.assertNotIn(label, again[runner_pools.DEAD_KEY])

    def gcp_stall_snapshot(self, **idle):
        label = "cmux-fleet-linux-x64"
        snapshot = copy.deepcopy(RECORDED)
        # 2026-11-21 23:46Z: 19 queued on the GCP label beside 428 available and 309 busy runners.
        snapshot["pools"][label] = {"queued": 19, "running": 309, "reserved_queued": 0, "oldest_queued_minutes": 12,
                                    **idle}
        snapshot["label_started"] = {label: runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=1))}
        return label, snapshot

    def test_an_owned_label_with_idle_runners_is_not_full_while_jobs_wait(self) -> None:
        # Detector: a few jobs the pool never takes must not move every x64 pool to Blacksmith while hundreds of
        # its runners are idle. Leo, 2026-11-19, on Blacksmith: "stop ... relying on it".
        label, snapshot = self.gcp_stall_snapshot(online=709, busy=309, idle=400)
        dead, started, notes = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertNotIn(label, dead)
        self.assertIn(label, started)
        self.assertTrue(any("400 runners idle" in note for note in notes))
        pools = runner_pools.load_pools()
        # A full mark an earlier pass wrote clears now.
        marked = {runner_pools.DEAD_KEY: {label: runner_pools.iso(NOW - dt.timedelta(minutes=5))}}
        value, _ = runner_pools.reconcile(marked, pools, dead_now=dead, served_now=started, now=NOW,
                                          covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
        for name in ("linux", "linux_2", "linux_8", "linux_16"):
            self.assertEqual(value[name], label, name)

    def test_an_owned_label_with_no_idle_runner_spills_once_a_job_waited(self) -> None:
        for idle in (0, runner_pools.OWNED_IDLE_HEADROOM):
            with self.subTest(idle=idle):
                label, snapshot = self.gcp_stall_snapshot(online=309 + idle, busy=309, idle=idle)
                dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
                self.assertIn(label, dead)
                self.assertNotIn(label, started)
                pools = runner_pools.load_pools()
                value, _ = runner_pools.reconcile({}, pools, dead_now=dead, served_now=started, now=NOW,
                                                  covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
                # A full GCP pool overflows to the Freestyle rung first (OWNED_FREESTYLE_LINUX); a pool too big for
                # its 8 vCPU VMs goes straight to Blacksmith. Leo, 2026-11-19: "stop ... relying on it".
                self.assertEqual(value["linux"], "cmux-freestyle-linux-x64")
                self.assertEqual(value["linux_16"], "blacksmith-16vcpu-ubuntu-2404")

    def test_a_freestyle_rung_that_waited_two_minutes_moves_its_pools_to_gcp(self) -> None:
        # Detector: 2026-11-26 19:40-20:30Z, Freestyle jobs started at p95 13.7 min, 20 still waited at 20:35Z (oldest
        # 28 min), while the Blacksmith cutoff (10 min) kept every Freestyle-led pool on the rung. Every Linux job
        # should start within 2 min (cmuxterm-hq goals/ci-linux-on-pool.md); the GCP pool after it starts one in
        # seconds. Leo, 2026-11-19: "We still keep Blacksmith sometimes, but stop fucking relying on it."
        rung, gcp = "cmux-freestyle-linux-x64", "cmux-fleet-linux-x64"
        pools = runner_pools.load_pools()
        fresh, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW)
        # Read the leaders from runner-pools.json, not a copied list: cmux#59644 put GCP back in front of the 8 vCPU
        # pools after this test named its own FREESTYLE_LED and GCP_LED, which left both names undefined on main.
        FREESTYLE_LED = [name for name, pool in pools.items() if pool["members"][0] == rung]
        GCP_LED = [name for name, pool in pools.items() if pool["members"][0] == gcp]
        self.assertTrue(GCP_LED)
        for oldest, moves in ((runner_pools.OWNED_STALL_MINUTES - 0.5, False),
                              (runner_pools.OWNED_STALL_MINUTES, True), (3, True)):
            with self.subTest(oldest=oldest):
                snapshot = copy.deepcopy(RECORDED)
                snapshot["pools"][rung] = {"queued": 7, "running": 40, "reserved_queued": 0,
                                           "oldest_queued_minutes": oldest}
                # The GCP label's own queue here waits under every cutoff, so it stays live and leads.
                snapshot["pools"][gcp] = {"queued": 3, "running": 600, "reserved_queued": 0,
                                          "oldest_queued_minutes": 0}
                snapshot["label_started"] = {rung: runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=1)),
                                             gcp: runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=1))}
                dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
                self.assertEqual(rung in dead, moves)
                self.assertNotIn(gcp, dead)
                value, _ = runner_pools.reconcile(fresh, pools, dead_now=dead, served_now=started, now=NOW,
                                                  covered=runner_pools.evidence_covers(None, snapshot, pools, now=NOW))
                # GCP leads every pool (cmux#59644) and is live here, so nothing leaves it.
                for name, spec in pools.items():
                    if spec.get("members") and spec["members"][0] == gcp:
                        self.assertEqual(value[name], gcp, name)
                # Once GCP is full too, a pool with the rung behind it overflows to the rung, or past it once
                # the rung waited 2 min.
                value, _ = runner_pools.reconcile(fresh, pools, dead_now=set(dead) | {gcp}, served_now=started,
                                                  now=NOW, covered=runner_pools.evidence_covers(None, snapshot, pools,
                                                                                                 now=NOW))
                rung_pools = [name for name, spec in pools.items() if rung in (spec.get("members") or [])]
                self.assertTrue(rung_pools)
                for name in rung_pools:
                    members = pools[name]["members"]
                    self.assertEqual(value[name], members[members.index(rung) + 1] if moves else rung, name)
        self.assertFalse(runner_pools.owned_stalled(rung, 0, 30))
        # Every owned lead has the 2 min cutoff now, the GCP label too (it kept the 10 min Blacksmith one until
        # 2026-12-06). Leo, 2026-12-06: "never accept these waits at face value, this goes for everybody".
        self.assertFalse(runner_pools.owned_stalled(gcp, 3, runner_pools.OWNED_STALL_MINUTES - 0.5))
        self.assertTrue(runner_pools.owned_stalled(gcp, 3, runner_pools.OWNED_STALL_MINUTES))
        self.assertTrue(runner_pools.owned_stalled("glaeda-linux-arm64", 1, runner_pools.OWNED_STALL_MINUTES))
        self.assertFalse(runner_pools.owned_stalled("blacksmith-4vcpu-ubuntu-2404", 3, 30))

    def test_idle_runners_do_not_count_before_the_stall_cutoff_and_a_bad_reading_keeps_the_queue_rule(self) -> None:
        label, quiet = self.gcp_stall_snapshot(idle=0)
        quiet["pools"][label]["oldest_queued_minutes"] = runner_pools.OWNED_STALL_MINUTES - 0.5
        self.assertNotIn(label, runner_pools.label_evidence(None, quiet, now=NOW)[0])
        for reading in ({}, {"idle": None}, {"idle": "400"}, {"idle": True}, {"idle": -1}):
            with self.subTest(reading=reading):
                label, snapshot = self.gcp_stall_snapshot(**reading)
                self.assertIn(label, runner_pools.label_evidence(None, snapshot, now=NOW)[0])

    def test_an_old_snapshot_does_not_make_the_gcp_pool_full(self) -> None:
        # 2026-11-22 09:37Z: the 09:02Z snapshot (35 min old) read cmux-fleet-linux-x64 1 queued, oldest 0 min, 884
        # running, a start at 09:03Z. 0 + 35 min of snapshot age crossed the cutoff, and every x64 pool went to
        # Blacksmith. Only the wait the snapshot measured makes our pool full.
        label = "cmux-fleet-linux-x64"
        snapshot = copy.deepcopy(RECORDED)
        snapshot["pools"][label] = {"queued": 1, "running": 884, "reserved_queued": 0, "oldest_queued_minutes": 0}
        snapshot["label_started"] = {label: runner_pools.iso(SNAPSHOT_AT + dt.timedelta(minutes=1))}
        later = SNAPSHOT_AT + dt.timedelta(minutes=35)
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=later)
        self.assertNotIn(label, dead)
        pools = runner_pools.load_pools()
        fresh, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=later)
        value, _ = runner_pools.reconcile(fresh, pools, dead_now=dead, served_now=started, now=later,
                                          covered=runner_pools.evidence_covers(None, snapshot, pools, now=later))
        for name in ("linux", "linux_2", "linux_8", "linux_16", "linux_32"):
            self.assertEqual(value[name], label, name)
        # A wait the snapshot did measure still overflows, however fresh the snapshot is.
        snapshot["pools"][label]["oldest_queued_minutes"] = 11
        dead, _, _ = runner_pools.label_evidence(None, snapshot, now=SNAPSHOT_AT)
        self.assertIn(label, dead)

    def test_linux_runner_stays_on_blacksmith_while_the_gcp_pool_is_live(self) -> None:
        # About 250 workflows read vars.LINUX_RUNNER with no fresh-machine check (release jobs among them), so
        # the mirror never names the persistent pool; feat-cmux-next readers fall through to the pool instead.
        pools = runner_pools.load_pools()
        value, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW)
        self.assertEqual(value["linux"], "cmux-fleet-linux-x64")
        self.assertEqual(runner_pools.mirror_target(value, pools, "linux"), "blacksmith-4vcpu-ubuntu-2404")
        marked = dict(value, **{runner_pools.DEAD_KEY: {"blacksmith-4vcpu-ubuntu-2404": runner_pools.iso(NOW)}})
        self.assertEqual(runner_pools.mirror_target(marked, pools, "linux"), "cmux-linux-4vcpu")
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": "blacksmith-4vcpu-ubuntu-2404"},
                                                    record=None, pools=pools), [])

    def test_the_gcp_label_leads_only_a_pool_that_needs_no_fresh_machine(self) -> None:
        good = {"a": {"why": "x", "members": ["cmux-fleet-linux-x64", "blacksmith-4vcpu-ubuntu-2404"]}}
        self.assertEqual(runner_pools.spec_problems(good), [])
        for bad in ({"why": "x", "members": ["cmux-fleet-linux-x64"]},
                    {"why": "x", "members": ["blacksmith-4vcpu-ubuntu-2404", "cmux-fleet-linux-x64"]},
                    {"why": "x", "members": ["cmux-fleet-linux-x64", "blacksmith-4vcpu-ubuntu-2404"],
                     "ephemeral_only": True},
                    {"why": "x", "members": ["blacksmith-4vcpu-ubuntu-2404"], "ephemeral_only": "yes"}):
            with self.subTest(spec=bad):
                self.assertTrue(runner_pools.spec_problems({"a": bad}))

    def test_freestyle_and_gcp_lead_in_either_order_a_pool_that_needs_no_fresh_machine(self) -> None:
        for good in (["cmux-fleet-linux-x64", "cmux-freestyle-linux-x64", "blacksmith-4vcpu-ubuntu-2404"],
                     ["cmux-freestyle-linux-x64", "cmux-fleet-linux-x64", "blacksmith-4vcpu-ubuntu-2404"],
                     ["cmux-freestyle-linux-x64", "blacksmith-4vcpu-ubuntu-2404"]):
            with self.subTest(members=good):
                self.assertEqual(runner_pools.spec_problems({"a": {"why": "x", "members": good}}), [])
        for bad in ({"why": "x", "members": ["cmux-fleet-linux-x64", "cmux-freestyle-linux-x64"]},
                    {"why": "x", "members": ["blacksmith-4vcpu-ubuntu-2404", "cmux-freestyle-linux-x64",
                                             "blacksmith-16vcpu-ubuntu-2404"]},
                    {"why": "x", "members": ["cmux-freestyle-linux-x64", "cmux-fleet-linux-x64"]},
                    {"why": "x", "members": ["cmux-freestyle-linux-x64", "blacksmith-4vcpu-ubuntu-2404",
                                             "cmux-fleet-linux-x64", "blacksmith-16vcpu-ubuntu-2404"]},
                    {"why": "x", "members": ["cmux-freestyle-linux-x64", "cmux-fleet-linux-x64",
                                             "blacksmith-4vcpu-ubuntu-2404"], "ephemeral_only": True},
                    {"why": "x", "members": ["cmux-freestyle-linux-x64", "blacksmith-4vcpu-ubuntu-2404"],
                     "ephemeral_only": True}):
            with self.subTest(spec=bad):
                self.assertTrue(runner_pools.spec_problems({"a": bad}))

    def test_an_owned_linux_vm_label_with_no_vm_online_is_dead(self) -> None:
        snapshot = self.owned_linux_snapshot(queued=3, running=0, oldest=15, started_ago=dt.timedelta(hours=3))
        dead, _, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertIn("glaeda-linux-arm64", dead)

    def test_an_owned_linux_vm_label_keeping_up_is_serving(self) -> None:
        # Under the 2 min cutoff (OWNED_STALL_MINUTES): a short wait while it starts jobs is serving.
        snapshot = self.owned_linux_snapshot(queued=2, running=2, oldest=1, started_ago=dt.timedelta(minutes=2))
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertNotIn("glaeda-linux-arm64", dead)
        self.assertIn("glaeda-linux-arm64", started)

    def test_a_stalled_blacksmith_mac_in_the_snapshot_is_dead(self) -> None:
        # simple_pool_picker.blacksmith_stalled(): a queued job waited 10 minutes, nothing runs there, and the
        # janitor's label_started shows no start since that job began to wait.
        snapshot = copy.deepcopy(RECORDED)
        snapshot["pools"]["blacksmith-6vcpu-macos-26"].update(queued=3, running=0, oldest_queued_minutes=9)
        snapshot["label_started"] = {"blacksmith-6vcpu-macos-26": runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=40))}
        dead, _, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertEqual(dead, {"blacksmith-6vcpu-macos-26"})
        # Owned labels in the snapshot are never pool members and are not read.
        snapshot["pools"]["glaeda-std-xcode-26.6"].update(queued=9, oldest_queued_minutes=60)
        snapshot["starved"] = [{"label": "glaeda-gui-std-xcode-26.6+glaeda-std-xcode-26.6", "queued": 1}]
        dead, _, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertEqual(dead, {"blacksmith-6vcpu-macos-26"})

    def test_a_need_label_that_started_nothing_while_a_job_waited_is_dead(self) -> None:
        # 2026-12-11..14: CMUX_CHANNEL_X86_64_RUNNER named a controller need-class label whose one host was offline;
        # its jobs waited with nothing started, `_dead` never named it, so cmux-machine-channel.yml's
        # linux_fat_runner never fell back to linux_16. The rule reads the cmux-need-* pattern, never a name.
        label = "cmux-need-made-up-shape"
        snapshot = copy.deepcopy(RECORDED)
        snapshot["label_started"] = {}
        snapshot["need"] = {label: {"queued": 2, "running": 0, "oldest_queued_minutes": 16}}
        dead, _, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertIn(label, dead)
        for name, change in [("waited under 15 min", {"oldest_queued_minutes": 5}), ("a job runs", {"running": 1}),
                             ("nothing queued", {"queued": 0})]:
            with self.subTest(name):
                busy = copy.deepcopy(snapshot)
                busy["need"][label].update(change)
                dead, _, _ = runner_pools.label_evidence(None, busy, now=NOW)
                self.assertNotIn(label, dead)
        served = copy.deepcopy(snapshot)
        served["label_started"] = {label: runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=2))}
        dead, started, _ = runner_pools.label_evidence(None, served, now=NOW)
        self.assertNotIn(label, dead)
        self.assertIn(label, started)
        # No pool names the label, yet the mark is written, and it is judged again every pass: past DEAD_TTL it
        # expires even without coverage (the next pass marks it again while it still starts nothing).
        value, _ = runner_pools.reconcile({runner_pools.DEAD_KEY: {}}, POOLS, dead_now={label}, served_now=set(),
                                          now=NOW, covered=set())
        self.assertIn(label, value[runner_pools.DEAD_KEY])
        value, _ = runner_pools.reconcile(value, POOLS, dead_now=set(), served_now=set(),
                                          now=NOW + runner_pools.DEAD_TTL, covered=set())
        self.assertNotIn(label, value[runner_pools.DEAD_KEY])

    def test_a_busy_blacksmith_mac_that_starts_jobs_is_not_dead(self) -> None:
        # 2026-11-08: blacksmith-6vcpu-macos-15 started four jobs of run 42503576472 at 17:28-17:31Z, one
        # still running, yet RUNNER_POOLS marked it dead at 17:34:13Z: other jobs had queued there over 10
        # minutes. A long queue on a label that starts jobs is load, not death; only a label that runs
        # nothing and started nothing while its oldest job waited is dead.
        stalled = copy.deepcopy(RECORDED)
        stalled["pools"]["blacksmith-6vcpu-macos-26"].update(queued=6, running=0, oldest_queued_minutes=25)
        stalled["label_started"] = {}
        # A start it shows is evidence it serves: that clears a mark the old rule wrote, at once.
        # No label_started map is no evidence either way.
        label = {"blacksmith-6vcpu-macos-26"}
        for name, change, served in [
            ("a job runs there", {"running": 1}, label),
            ("a job started after the oldest began to wait",
             {"label_started": runner_pools.iso(SNAPSHOT_AT - dt.timedelta(minutes=3))}, label),
            ("no start evidence in the snapshot", {"no_label_started": True}, set()),
        ]:
            with self.subTest(name):
                snapshot = copy.deepcopy(stalled)
                if "running" in change:
                    snapshot["pools"]["blacksmith-6vcpu-macos-26"]["running"] = change["running"]
                if "label_started" in change:
                    snapshot["label_started"] = {"blacksmith-6vcpu-macos-26": change["label_started"]}
                if change.get("no_label_started"):
                    del snapshot["label_started"]
                dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
                self.assertEqual(dead, set())
                self.assertEqual(started, served)
        # The control: nothing runs, and the last start is older than the oldest wait.
        dead, _, _ = runner_pools.label_evidence(None, stalled, now=NOW)
        self.assertEqual(dead, {"blacksmith-6vcpu-macos-26"})

    def test_dead_label_entries_split_on_comma_and_plus(self) -> None:
        # cmux#27114's DeadLabel.as_json(): label sets joined with ",", live members listed.
        snapshot = dict(RECORDED, dead_labels=[{
            "label": "blacksmith-16vcpu-ubuntu-2404", "family": "linux", "queued": 4,
            "oldest_queued_minutes": 6, "live": ["blacksmith-32vcpu-ubuntu-2404"]}])
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=NOW)
        self.assertEqual(dead, {"blacksmith-16vcpu-ubuntu-2404"})
        self.assertEqual(started, {"blacksmith-32vcpu-ubuntu-2404"})
        self.assertEqual(runner_pools._labels("a,b+c"), {"a", "b", "c"})

    def test_probe_health_per_label(self) -> None:
        fresh = dict(copy.deepcopy(RECORDED), label_started={})
        dead, started, _ = runner_pools.label_evidence(health({
            "blacksmith-32vcpu-ubuntu-2404": "stalled", "blacksmith-16vcpu-ubuntu-2404": "started"}), fresh, now=NOW)
        self.assertEqual(dead, {"blacksmith-32vcpu-ubuntu-2404"})
        self.assertEqual(started, {"blacksmith-16vcpu-ubuntu-2404"})

    def test_a_probe_stall_without_a_fresh_snapshot_marks_nothing_dead(self) -> None:
        # Run 44296348389, 11:37Z on 2026-11-18: the cmux-bot App's budget was spent, the snapshot read
        # returned 403 ("judging on the probe alone"), and the 4, 8, 16 and 32 vCPU probes, queued behind the
        # org's vCPU cap while 2,618 jobs waited, read "stalled"; all four were marked dead and every Linux pool
        # was squeezed onto 2 vCPU. A stall cannot tell a dead size from a full cap without the janitor's starts.
        probe = health({"blacksmith-4vcpu-ubuntu-2404": "stalled", "blacksmith-8vcpu-ubuntu-2404": "stalled",
                        "blacksmith-2vcpu-ubuntu-2404": "started"})
        stale = dict(copy.deepcopy(RECORDED), label_started={},
                     generated_at=runner_pools.iso(NOW - runner_pools.SNAPSHOT_MAX_AGE - dt.timedelta(minutes=1)))
        for snapshot in (None, stale, dict(copy.deepcopy(RECORDED), truncated=True)):
            with self.subTest(snapshot=bool(snapshot)):
                dead, started, notes = runner_pools.label_evidence(probe, snapshot, now=NOW)
                self.assertEqual(dead, set())
                self.assertEqual(started, {"blacksmith-2vcpu-ubuntu-2404"})
                self.assertTrue(any("no fresh janitor snapshot" in note for note in notes), notes)
        # The marks already there keep their state: no fresh evidence, so none expires or is renewed, and a
        # probe start still clears its label.
        pools = runner_pools.load_pools()
        since = runner_pools.iso(NOW - dt.timedelta(minutes=5))
        current = {"_dead": {"blacksmith-4vcpu-ubuntu-2404": since, "blacksmith-2vcpu-ubuntu-2404": since}}
        dead, started, _ = runner_pools.label_evidence(probe, None, now=NOW)
        value, _ = runner_pools.reconcile(current, pools, dead_now=dead, served_now=started, now=NOW,
                                          covered=runner_pools.evidence_covers(probe, None, pools, now=NOW))
        self.assertEqual(value["_dead"], {"blacksmith-4vcpu-ubuntu-2404": since})

    def test_no_evidence_retires_nothing(self) -> None:
        # Fail closed: with CI_CLOUD_LABEL_HEALTH absent (cmux#27121 not deployed) and no snapshot,
        # nothing is marked dead, and the pools stay on their first members (passing over an owned Linux VM label
        # no runner has served yet, runner_pools.unproven()).
        dead, started, _ = runner_pools.label_evidence(None, None, now=NOW)
        self.assertEqual((dead, started), (set(), set()))
        switch = Main.Switch()
        self.assertEqual(runner_pools.main([], {"RUNNER_POOLS": ""}, api=Main.Api(None), switch=switch, now=NOW), 0)
        value = json.loads(switch.writes[0][1])
        self.assertEqual(value["_dead"], {})
        for name, spec in runner_pools.load_pools().items():
            self.assertEqual(value[name], next(m for m in spec["members"] if not runner_pools.unproven(m, {})))

    def test_an_undated_stale_or_future_snapshot_decides_nothing(self) -> None:
        stalled = copy.deepcopy(RECORDED)
        stalled["pools"]["blacksmith-6vcpu-macos-26"].update(queued=3, running=0, oldest_queued_minutes=30)
        stalled["label_started"] = {}
        stalled["dead_labels"] = [{"label": "blacksmith-16vcpu-ubuntu-2404", "live": []}]
        dead, _, _ = runner_pools.label_evidence(None, stalled, now=NOW)
        self.assertEqual(dead, {"blacksmith-6vcpu-macos-26", "blacksmith-16vcpu-ubuntu-2404"})
        for generated in (None, "yesterday", "2026-10-28T22:53:37",
                          runner_pools.iso(NOW - runner_pools.SNAPSHOT_MAX_AGE - dt.timedelta(minutes=1)),
                          runner_pools.iso(NOW + dt.timedelta(hours=1))):
            with self.subTest(generated=generated):
                snapshot = dict(stalled, generated_at=generated)
                dead, started, notes = runner_pools.label_evidence(None, snapshot, now=NOW)
                self.assertEqual((dead, started), (set(), set()))
                self.assertTrue(notes)

    def test_old_or_unreadable_health_decides_nothing(self) -> None:
        old = health({"blacksmith-32vcpu-ubuntu-2404": "stalled"}, checked=NOW - dt.timedelta(hours=1))
        future = health({"blacksmith-32vcpu-ubuntu-2404": "stalled"}, checked=NOW + dt.timedelta(hours=1))
        for value in (old, future, {"labels": []}, {"checked": "2026-10-28T22:00:00", "labels": {}}):
            dead, started, notes = runner_pools.label_evidence(value, None, now=NOW)
            self.assertEqual((dead, started), (set(), set()))
            self.assertTrue(notes)


class Reconcile(unittest.TestCase):
    def run_once(self, current, dead=(), served=(), now=NOW):
        return runner_pools.reconcile(current, POOLS, dead_now=dead, served_now=served, now=now)

    def test_first_pass_points_every_pool_at_its_first_member(self) -> None:
        value, _ = self.run_once({})
        self.assertEqual(value["linux"], "blacksmith-32vcpu-ubuntu-2404")
        self.assertEqual(value["macos_26"], "blacksmith-6vcpu-macos-26")
        self.assertEqual(value["macos_26_large"], "blacksmith-12vcpu-macos-26")
        self.assertEqual(value["_dead"], {})

    def test_a_dead_member_flips_its_pools_to_the_next(self) -> None:
        value, lines = self.run_once({}, dead={"blacksmith-6vcpu-macos-26"})
        self.assertEqual(value["macos_26"], "blacksmith-12vcpu-macos-26")
        self.assertEqual(value["macos_26_large"], "blacksmith-12vcpu-macos-26")
        self.assertIn("pools.macos_26: unset -> blacksmith-12vcpu-macos-26", lines)

    def test_a_mark_holds_until_it_expires_or_the_label_starts_a_job(self) -> None:
        first, _ = self.run_once({}, dead={"blacksmith-32vcpu-ubuntu-2404"})
        self.assertEqual(first["linux"], "blacksmith-16vcpu-ubuntu-2404")
        held, _ = self.run_once(first, now=NOW + dt.timedelta(minutes=20))
        self.assertEqual(held["linux"], "blacksmith-16vcpu-ubuntu-2404")
        expired, _ = self.run_once(first, now=NOW + runner_pools.DEAD_TTL)
        self.assertEqual(expired["linux"], "blacksmith-32vcpu-ubuntu-2404")
        probed, _ = self.run_once(first, served={"blacksmith-32vcpu-ubuntu-2404"}, now=NOW + dt.timedelta(minutes=5))
        self.assertEqual(probed["linux"], "blacksmith-32vcpu-ubuntu-2404")

    def test_every_member_dead_keeps_the_first(self) -> None:
        # No smaller x64 size is declared in POOLS, so the release valve has nowhere to go.
        value, _ = self.run_once({}, dead={"blacksmith-32vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404"})
        self.assertEqual(value["linux"], "blacksmith-32vcpu-ubuntu-2404")

    def test_every_member_dead_never_leaves_the_declared_members(self) -> None:
        # 2026-11-18 from 13:18Z: a release valve sent linux_16 and linux_8 to blacksmith-2vcpu-ubuntu-2404, a member
        # of neither. cmux-tui's thin legs took 25-44 min instead of 2-8, and 7 aarch64 legs failed with rustc OOM
        # (job 134837837144). A too-small size makes a memory-heavy job fail, not only wait.
        pools = runner_pools.load_pools()
        linux_sizes = {f"blacksmith-{n}vcpu-ubuntu-2404" for n in (2, 4, 8, 16, 32)} \
            | {f"cmux-linux-{n}vcpu" for n in (2, 4, 8, 16, 32)}
        ns_sizes = {m for spec in pools.values() for m in runner_pools.members(spec) if runner_pools.namespace(m)}
        for dead in ({"blacksmith-4vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404",
                      "blacksmith-32vcpu-ubuntu-2404", "cmux-linux-4vcpu", "cmux-linux-8vcpu", "cmux-linux-16vcpu",
                      "cmux-linux-32vcpu"}, linux_sizes, linux_sizes | ns_sizes):
            value, lines = runner_pools.reconcile({}, pools, dead_now=dead, served_now=(), now=NOW)
            outside = {name: value[name] for name in pools if value[name] not in runner_pools.members(pools[name])}
            self.assertEqual(outside, {})
            # A pool with every member dead keeps its first declared one; linux_16 and linux_8 lead with the live owned
            # GCP label since #48881. linux_4 now carries a Namespace member so it fails over to Namespace when only
            # Blacksmith is dead, and reaches all-dead when both sponsors are dead.
            self.assertEqual(value["linux_16"], runner_pools.members(pools["linux_16"])[0])
            self.assertEqual(value["linux_8"], runner_pools.members(pools["linux_8"])[0])
            all_dead = [name for name in pools if set(runner_pools.members(pools[name])) <= dead]
            if ns_sizes <= dead:
                self.assertIn("linux_4", all_dead)
            else:
                self.assertEqual(value["linux_4"], "nscloud-ubuntu-24.04-amd64-4x16")
            for name in all_dead:
                self.assertEqual(value[name], runner_pools.members(pools[name])[0])
                self.assertTrue(any("every member is dead" in line and f"pools.{name}:" in line for line in lines), lines)
        # The writer resets a value outside a pool's members, and --check refuses it.
        current, dropped = runner_pools.parse_value(json.dumps({**value, "linux_16": "blacksmith-2vcpu-ubuntu-2404"}),
                                                    pools)
        self.assertNotIn("linux_16", current)
        self.assertTrue(any("linux_16" in line for line in dropped), dropped)
        again, _ = runner_pools.reconcile(current, pools, dead_now=(), served_now=(), now=NOW)
        self.assertEqual(again["linux_16"], runner_pools.members(pools["linux_16"])[0])
        self.assertTrue(runner_pools.value_problems({**value, "linux_16": "blacksmith-2vcpu-ubuntu-2404"}, pools))
        for spec in pools.values():
            self.assertEqual(runner_pools.allowed(spec, pools), runner_pools.members(spec))

    def test_a_pool_never_goes_below_min_vcpu(self) -> None:
        # 2026-11-18 11:47Z-13:18Z: with 16, 8 and 32 vCPU marked dead the valve put linux_16 on 4 and then 2 vCPU,
        # and every fat-LTO cmux-tui tree build there was SIGKILLed out of memory (run 44289517882, acpmux rustc on
        # blacksmith-4vcpu-ubuntu-2404, then 12 runs on 2 vCPU), so no tree published and the NEXT nightlies failed.
        pools = {
            "linux_2": {"why": "x", "members": ["blacksmith-2vcpu-ubuntu-2404", "blacksmith-4vcpu-ubuntu-2404"]},
            "linux_4": {"why": "x", "members": ["blacksmith-4vcpu-ubuntu-2404", "blacksmith-16vcpu-ubuntu-2404"]},
            "linux_8": {"why": "x", "members": ["blacksmith-8vcpu-ubuntu-2404", "blacksmith-4vcpu-ubuntu-2404"]},
            "linux_16": {"why": "x", "min_vcpu": 8,
                         "members": ["blacksmith-16vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404",
                                     "blacksmith-32vcpu-ubuntu-2404"]},
        }
        self.assertEqual(runner_pools.spec_problems(pools), [])
        dead = {"blacksmith-16vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404",
                "blacksmith-4vcpu-ubuntu-2404"}
        value, _ = runner_pools.reconcile({}, pools, dead_now=dead, served_now=(), now=NOW)
        # It waits on its own first member rather than taking a size its jobs are killed on.
        self.assertEqual(value["linux_16"], "blacksmith-16vcpu-ubuntu-2404")
        self.assertEqual(value["linux_8"], "blacksmith-8vcpu-ubuntu-2404")  # no valve: it keeps its first member
        # A value below the floor is not allowed, so a hand edit is reset too.
        self.assertTrue(runner_pools.value_problems({**value, "linux_16": "blacksmith-4vcpu-ubuntu-2404"}, pools))

    def test_a_large_pool_declares_its_memory_floor(self) -> None:
        pools = {"linux_16": {"why": "x", "members": ["blacksmith-16vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404"]}}
        self.assertTrue(any("min_vcpu" in problem for problem in runner_pools.spec_problems(pools)))
        below = {"linux_16": {"why": "x", "min_vcpu": 16,
                              "members": ["blacksmith-16vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404"]}}
        self.assertTrue(any("below its min_vcpu" in problem for problem in runner_pools.spec_problems(below)))
        bad = {"linux_16": {"why": "x", "min_vcpu": "8", "members": ["blacksmith-16vcpu-ubuntu-2404"]}}
        self.assertTrue(any("positive whole number" in problem for problem in runner_pools.spec_problems(bad)))
        # The declared fat-LTO pools keep 8 vCPU (32 GB) as their floor.
        declared = runner_pools.load_pools()
        for name in ("linux_16", "linux_32"):
            with self.subTest(pool=name):
                self.assertEqual(runner_pools.memory_floor(declared[name]), 8)

    def test_no_change_keeps_the_value_byte_for_byte(self) -> None:
        value, _ = self.run_once({})
        again, lines = self.run_once(value, now=NOW + dt.timedelta(minutes=10))
        self.assertEqual(runner_pools.render(again), runner_pools.render(value))
        self.assertEqual(lines, [])


class ProofByKind(unittest.TestCase):
    """Coordinator's decision, 2026-11-26: "Proof depends on the label's kind: online runners for persistent labels,
    a start seen recently for per-job labels like Freestyle and the owned VMs, and the vendor's signal for
    Blacksmith." """

    FREESTYLE = "cmux-freestyle-linux-x64"
    GCP = "cmux-fleet-linux-x64"
    MARK = dt.datetime(2026, 11, 26, 12, 51, 1, tzinfo=dt.timezone.utc)
    # The pools as declared on 2026-11-26, Freestyle leading the 2, 4 and 8 vCPU ones, so these tests judge the proof
    # rule, not whichever member .github/runners.json puts first today (cmux#59644 has since put GCP first).
    POOLS = {
        "linux": {"why": "x", "members": [FREESTYLE, GCP, "blacksmith-4vcpu-ubuntu-2404"]},
        "linux_2": {"why": "x", "members": [FREESTYLE, GCP, "blacksmith-2vcpu-ubuntu-2404"]},
        "linux_8": {"why": "x", "members": [FREESTYLE, GCP, "blacksmith-8vcpu-ubuntu-2404"]},
        "linux_16": {"why": "x", "members": [GCP, "blacksmith-16vcpu-ubuntu-2404"]},
        "linux_32": {"why": "x", "members": [GCP, "blacksmith-32vcpu-ubuntu-2404"]},
    }
    FREESTYLE_LED = ("linux", "linux_2", "linux_8")
    GCP_LED = ("linux_16", "linux_32")

    def setUp(self) -> None:
        patcher = mock.patch.object(runner_pools, "load_pools", lambda *a, **k: copy.deepcopy(self.POOLS))
        patcher.start()
        self.addCleanup(patcher.stop)

    def snapshot(self, now, *, starts, pools=None):
        snapshot = copy.deepcopy(RECORDED)
        snapshot["generated_at"] = runner_pools.iso(now - dt.timedelta(minutes=2))
        snapshot["pools"][self.FREESTYLE] = {"queued": 0, "running": 0, "reserved_queued": 0,
                                             "oldest_queued_minutes": 0}
        snapshot["pools"][self.GCP] = {"queued": 0, "running": 300, "reserved_queued": 0, "oldest_queued_minutes": 0,
                                       "online": 400, "busy": 300, "idle": 100}
        snapshot["pools"].update(pools or {})
        snapshot["label_started"] = {label: runner_pools.iso(when) for label, when in starts.items()}
        return snapshot

    def step(self, current, now, snapshot):
        pools = runner_pools.load_pools()
        dead, started, _ = runner_pools.label_evidence(None, snapshot, now=now)
        starts_now, online = runner_pools.owned_readings(snapshot, now=now)
        value, lines = runner_pools.reconcile(
            runner_pools.parse_value(runner_pools.render(current), pools)[0], pools, dead_now=dead,
            served_now=started, now=now, covered=runner_pools.evidence_covers(None, snapshot, pools, now=now),
            starts_now=starts_now, online=online)
        return value, lines

    def test_an_expired_full_mark_on_a_per_job_label_waits_for_a_start_after_the_mark(self) -> None:
        # 2026-11-26: the full mark on Freestyle from 12:51:01Z expired at 13:27Z with its queue drained, and linux,
        # linux_2 and linux_8 moved back onto it ("dead mark expired; it may take jobs again") with no start there
        # since the mark. They now stay on the GCP label until a start after the mark, or for at most 2 hours.
        fresh, _ = runner_pools.reconcile({}, runner_pools.load_pools(), dead_now=(), served_now=(), now=self.MARK)
        current = {**fresh, **{name: self.GCP for name in self.FREESTYLE_LED},
                   runner_pools.DEAD_KEY: {self.FREESTYLE: runner_pools.iso(self.MARK)}}
        expiry = dt.datetime(2026, 11, 26, 13, 27, 2, tzinfo=dt.timezone.utc)
        before_mark = {self.FREESTYLE: self.MARK - dt.timedelta(minutes=1), self.GCP: expiry - dt.timedelta(minutes=1)}
        value, lines = self.step(current, expiry, self.snapshot(expiry, starts=before_mark))
        self.assertIn(f"{self.FREESTYLE}: dead mark expired; it may take jobs again", lines)
        for name in self.FREESTYLE_LED:
            self.assertEqual(value[name], self.GCP, name)
        self.assertEqual(value[runner_pools.PROOF_WAIT_KEY], {self.FREESTYLE: runner_pools.iso(self.MARK)})
        self.assertNotIn(self.FREESTYLE, value[runner_pools.DEAD_KEY])
        # A pass later with still no start: still passed over, the wait unchanged.
        later = expiry + dt.timedelta(minutes=10)
        held, _ = self.step(value, later, self.snapshot(later, starts=before_mark))
        self.assertEqual(held["linux"], self.GCP)
        self.assertEqual(held[runner_pools.PROOF_WAIT_KEY], {self.FREESTYLE: runner_pools.iso(self.MARK)})
        # A start after the mark (a canary, a straggler) proves room: the pools lead with Freestyle again.
        started = later + dt.timedelta(minutes=5)
        proven, _ = self.step(held, started, self.snapshot(started, starts={
            **before_mark, self.FREESTYLE: started - dt.timedelta(minutes=1)}))
        for name in self.FREESTYLE_LED:
            self.assertEqual(proven[name], self.FREESTYLE, name)
        self.assertNotIn(runner_pools.PROOF_WAIT_KEY, proven)
        # With no start at all, the wait ends 2 hours after the mark and the pools try Freestyle again.
        capped_at = self.MARK + runner_pools.PROOF_WAIT_CAP + dt.timedelta(minutes=1)
        retried, lines = self.step(held, capped_at, self.snapshot(capped_at, starts=before_mark))
        for name in self.FREESTYLE_LED:
            self.assertEqual(retried[name], self.FREESTYLE, name)
        self.assertNotIn(runner_pools.PROOF_WAIT_KEY, retried)
        self.assertTrue(any("trying it again" in line for line in lines), lines)

    def test_a_pool_moves_onto_a_per_job_label_only_after_a_recent_start(self) -> None:
        now = dt.datetime(2026, 11, 26, 14, 0, tzinfo=dt.timezone.utc)
        current = {"linux": self.GCP, runner_pools.DEAD_KEY: {}}
        stale = {self.FREESTYLE: now - dt.timedelta(minutes=45)}
        value, lines = self.step(current, now, self.snapshot(now, starts=stale))
        self.assertEqual(value["linux"], self.GCP)
        self.assertTrue(any(line.startswith(f"pools.linux: {self.FREESTYLE} (runners register per job)")
                            for line in lines), lines)
        fresh = {self.FREESTYLE: now - dt.timedelta(minutes=10)}
        value, _ = self.step(current, now, self.snapshot(now, starts=fresh))
        self.assertEqual(value["linux"], self.FREESTYLE)
        # A pool already on the label stays: an idle per-job label starts nothing, and the stall rule judges it.
        kept, _ = self.step({"linux": self.FREESTYLE, runner_pools.DEAD_KEY: {}}, now, self.snapshot(now, starts=stale))
        self.assertEqual(kept["linux"], self.FREESTYLE)
        # Without a snapshot reading nothing is refused on a guess.
        guessed, _ = runner_pools.reconcile(current, runner_pools.load_pools(), dead_now=(), served_now=(), now=now)
        self.assertEqual(guessed["linux"], self.FREESTYLE)

    def test_a_sized_owned_label_no_runner_carries_is_never_chosen(self) -> None:
        # 2026-12-14 21:01:01Z: blacksmith-16vcpu-ubuntu-2404 and the owned GCP label were marked dead, and linux_16
        # moved onto cmux-linux-16vcpu, a declared label that no runner of the organization or the repository carried.
        now = dt.datetime(2026, 12, 14, 21, 1, tzinfo=dt.timezone.utc)
        sized = "cmux-linux-16vcpu"
        pools = copy.deepcopy(self.POOLS)
        pools["linux_16"]["members"] = [self.GCP, "blacksmith-16vcpu-ubuntu-2404", sized, "blacksmith-8vcpu-ubuntu-2404"]
        dead = {self.GCP: "2026-12-14T21:01:01Z", "blacksmith-16vcpu-ubuntu-2404": "2026-12-14T21:01:01Z"}
        current = {"linux_16": "blacksmith-16vcpu-ubuntu-2404", runner_pools.DEAD_KEY: dead}
        with mock.patch.object(runner_pools, "load_pools", lambda *a, **k: copy.deepcopy(pools)):
            snapshot = self.snapshot(now, starts={})
            # The roster read listed the owned labels and no runner carries the sized one: it is passed over.
            snapshot["owned_runners"] = {"read_at": runner_pools.iso(now), "labels": {
                self.GCP: {"online": 0, "busy": 0, "idle": 0}}}
            value, lines = self.step(current, now, snapshot)
            self.assertEqual(value["linux_16"], "blacksmith-8vcpu-ubuntu-2404")
            # One runner online on it: the label is a member again.
            snapshot["owned_runners"]["labels"][sized] = {"online": 1, "busy": 0, "idle": 1}
            value, _ = self.step(current, now, snapshot)
            self.assertEqual(value["linux_16"], sized)
            # No roster read (a refused or failed one): a pool never moves onto a label with no runner count
            # (Leo, 2026-12-17: "jobs only to labels with live runners").
            del snapshot["owned_runners"]
            value, _ = self.step(current, now, snapshot)
            self.assertEqual(value["linux_16"], "blacksmith-8vcpu-ubuntu-2404")

    def test_a_persistent_label_with_no_runner_online_is_refused(self) -> None:
        # The dead-label test: a persistent label the roster shows with 0 runners online takes no pool.
        now = dt.datetime(2026, 11, 26, 14, 0, tzinfo=dt.timezone.utc)
        empty = {self.GCP: {"queued": 0, "running": 0, "reserved_queued": 0, "oldest_queued_minutes": 0,
                            "online": 0, "busy": 0, "idle": 0}}
        current = {name: self.GCP for name in self.GCP_LED}
        current[runner_pools.DEAD_KEY] = {}
        value, lines = self.step(current, now, self.snapshot(now, starts={}, pools=empty))
        self.assertEqual(value["linux_16"], "blacksmith-16vcpu-ubuntu-2404")
        self.assertEqual(value["linux_32"], "blacksmith-32vcpu-ubuntu-2404")
        self.assertIn(f"pools.linux_16: {self.GCP} has no runner online; passed over", lines)
        # Runners online again: the pools come back.
        back, _ = self.step(value, now, self.snapshot(now, starts={}))
        self.assertEqual(back["linux_16"], self.GCP)
        # A start there in the last few minutes outweighs a zero count (a roster read that missed its group).
        recent = {self.GCP: now - dt.timedelta(minutes=3)}
        kept, _ = self.step(current, now, self.snapshot(now, starts=recent, pools=empty))
        self.assertEqual(kept["linux_16"], self.GCP)
        # An unread roster (no online count) refuses nothing.
        unread = {self.GCP: {"queued": 0, "running": 0, "reserved_queued": 0, "oldest_queued_minutes": 0}}
        kept, _ = self.step(current, now, self.snapshot(now, starts={}, pools=unread))
        self.assertEqual(kept["linux_16"], self.GCP)


class LiveOnly(unittest.TestCase):
    """Leo, 2026-12-17: "jobs only to labels with live runners". RUNNER_POOLS was rewritten at 10:12Z with every
    linux pool on cmux-fleet-linux-x64 while that label had 0 online runners."""
    GCP = "cmux-fleet-linux-x64"
    B4 = "blacksmith-4vcpu-ubuntu-2404"
    B8 = "blacksmith-8vcpu-ubuntu-2404"
    POOLS = {"linux": {"why": "x", "members": [GCP, B4, B8]}}
    NOW = dt.datetime(2026, 12, 17, 10, 12, tzinfo=dt.timezone.utc)

    def run_pass(self, current, snapshot):
        _, online = runner_pools.owned_readings(snapshot, now=self.NOW)
        return runner_pools.reconcile({"linux": current} if current else {}, self.POOLS, dead_now=(), served_now=(),
                                      now=self.NOW, online=online)

    def snap(self, pools, minutes=1):
        return {"generated_at": runner_pools.iso(self.NOW - dt.timedelta(minutes=minutes)), "pools": pools}

    def test_a_member_with_no_runner_online_is_never_chosen(self) -> None:
        snapshot = self.snap({self.GCP: {"online": 0}})
        value, _ = self.run_pass(self.B4, snapshot)
        self.assertEqual(value["linux"], self.B4)
        value, lines = self.run_pass(self.GCP, snapshot)
        self.assertEqual(value["linux"], self.B4)
        self.assertTrue(any("no runner online" in line for line in lines), lines)

    def test_a_runner_online_makes_the_member_available(self) -> None:
        value, _ = self.run_pass(self.B4, self.snap({self.GCP: {"online": 3}}))
        self.assertEqual(value["linux"], self.GCP)

    def test_a_stale_or_missing_census_never_switches_a_pool_and_says_why(self) -> None:
        for name, snapshot in (("stale", self.snap({self.GCP: {"online": 5}}, minutes=60)), ("missing", None),
                               ("no count", self.snap({self.GCP: {"queued": 0}}))):
            with self.subTest(name):
                value, lines = self.run_pass(self.B4, snapshot)
                self.assertEqual(value["linux"], self.B4)
                self.assertTrue(any(self.GCP in line and "no runner count" in line for line in lines), lines)
                value, _ = self.run_pass(self.GCP, snapshot)
                self.assertEqual(value["linux"], self.GCP)

    def test_every_member_dead_keeps_the_current_value_never_a_dead_label(self) -> None:
        dead = self.snap({self.GCP: {"online": 0}, self.B4: {"online": 0}, self.B8: {"online": 0}})
        _, online = runner_pools.owned_readings(dead, now=self.NOW)
        for current in (self.B8, self.B4):
            value, _ = runner_pools.reconcile({"linux": current}, self.POOLS, dead_now=(self.B4, self.B8),
                                              served_now=(), now=self.NOW, online=online)
            self.assertEqual(value["linux"], current)
        # Only the owned label is read dead and the others are marked dead: the pool stays where it is.
        value, _ = runner_pools.reconcile({"linux": self.B4}, self.POOLS, dead_now=(self.B4, self.B8), served_now=(),
                                          now=self.NOW, online={self.GCP: 0})
        self.assertEqual(value["linux"], self.B4)
        # Nothing to keep: the declared first member.
        value, _ = runner_pools.reconcile({}, self.POOLS, dead_now=(self.B4, self.B8), served_now=(), now=self.NOW,
                                          online={self.GCP: 0})
        self.assertEqual(value["linux"], self.GCP)


class NeverHosted(unittest.TestCase):
    def test_a_non_hosted_pool_never_resolves_to_a_hosted_label(self) -> None:
        # Hosted runners are not in the declared set: whatever is dead, a pool not marked hosted
        # picks one of its own Blacksmith members, never ubuntu-* or macos-*.
        pools = runner_pools.load_pools()
        every = {label for spec in pools.values() for label in runner_pools.members(spec)}
        value, _ = runner_pools.reconcile({}, pools, dead_now=every, served_now=(), now=NOW)
        for name, spec in pools.items():
            if not spec.get("hosted"):
                self.assertTrue(runner_pools.EPHEMERAL.match(value[name]) or runner_pools.owned_lead(value[name]),
                                value[name])
                self.assertNotRegex(value[name], runner_pools.HOSTED)
        current, dropped = runner_pools.parse_value(json.dumps({"linux": "ubuntu-24.04"}), pools)
        self.assertNotIn("linux", current)
        self.assertTrue(dropped)

    def test_the_overflow_switch_never_writes_a_hosted_label(self) -> None:
        # The switch that moves the old variables (LINUX_RUNNER, CI_TRUSTED_RUNNER) never points one
        # at GitHub-hosted Ubuntu or macOS, with or without an override asking it to.
        import cloud_overflow_switch as switch
        for overrides in (None, json.dumps({"LINUX_RUNNER": "ubuntu-24.04"}),
                          json.dumps({"MACOS_RUNNER_15": "macos-15"})):
            values, _ = switch.failover_values("/Applications/Xcode_26.6.app", overrides)
            for name, value in values.items():
                with self.subTest(overrides=overrides, variable=name):
                    self.assertNotRegex(str(value), r"^(?:ubuntu|macos|windows)-")


class HostedOverrideRetired(unittest.TestCase):
    # Leo, 2026-11-19: "Like, why the f*** do you keep having the f***ing GitHub hosted runners? F*** GitHub." The
    # 2026-11-17 outage override (cmux#45710) stayed set and sent cmux jobs to GitHub-hosted Ubuntu all day; the
    # variable now routes nothing, every pass takes a hosted label back to Blacksmith, and --check fails while it is set.
    ON = {"CI_LINUX_HOSTED_RUNNER": "ubuntu-24.04"}
    X64 = ("linux", "linux_2", "linux_4", "linux_8", "linux_16", "linux_32", "promotion")

    def test_the_variable_adds_no_member(self) -> None:
        declared = runner_pools.load_pools(env={})
        for raw in ("ubuntu-24.04", "ubuntu-22.04", "ubuntu-latest", "", "blacksmith-4vcpu-ubuntu-2404"):
            with self.subTest(raw=raw):
                self.assertEqual(runner_pools.load_pools(env={"CI_LINUX_HOSTED_RUNNER": raw}), declared)
        for name, spec in declared.items():
            for member in spec.get("members", []):
                if runner_pools.HOSTED.match(member):
                    self.assertTrue(spec.get("hosted"), f"{name}: {member}")

    def test_a_pass_takes_a_hosted_pool_and_its_mirror_back_to_blacksmith(self) -> None:
        before = runner_pools.reconcile({}, runner_pools.load_pools(env={}), dead_now=(), served_now=(), now=NOW)[0]
        hosted = dict(before, **dict.fromkeys(self.X64, "ubuntu-24.04"))
        switch = Main.Switch({"LINUX_RUNNER": "ubuntu-24.04"})
        env = {"RUNNER_POOLS": runner_pools.render(hosted), **self.ON}
        self.assertEqual(runner_pools.main([], env, api=Main.Api(None), switch=switch, now=NOW), 0)
        [(name, raw), mirrored] = switch.writes
        self.assertEqual(name, "RUNNER_POOLS")
        self.assertEqual({k: json.loads(raw)[k] for k in self.X64}, {k: before[k] for k in self.X64})
        # LINUX_RUNNER (read with no fresh-machine check) takes the pool's first live Blacksmith member (mirror_target()).
        self.assertEqual(mirrored, ("LINUX_RUNNER", runner_pools.mirror_target(before, runner_pools.load_pools(env={}),
                                                                              "linux")))

    def test_check_fails_while_the_variable_is_set(self) -> None:
        good = runner_pools.render(runner_pools.reconcile({}, runner_pools.load_pools(env={}), dead_now=(),
                                                          served_now=(), now=NOW)[0])
        env = {"RUNNER_POOLS": good, "LINUX_RUNNER": json.loads(good)["linux"]}
        self.assertEqual(runner_pools.main(["--check"], env), 0)
        self.assertEqual(runner_pools.main(["--check"], dict(env, **self.ON)), 1)
        self.assertEqual(runner_pools.main(["--check"], dict(env, LINUX_RUNNER="ubuntu-24.04")), 1)

    def test_the_mirror_moves_a_hosted_label_and_keeps_an_owned_one(self) -> None:
        value = {"linux": "blacksmith-4vcpu-ubuntu-2404"}
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": "ubuntu-24.04"}, record=None),
                         [("LINUX_RUNNER", "blacksmith-4vcpu-ubuntu-2404")])
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": "cmux-need-hq-m"}, record=None), [])

    def test_channel_override_is_moved_off_a_stale_need_label(self) -> None:
        pools = runner_pools.load_pools()
        value, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW)
        target = value["linux_16"]
        self.assertNotEqual(target, "cmux-need-build-highmem")
        self.assertEqual(runner_pools.mirror_writes(
            value, {"CMUX_CHANNEL_X86_64_RUNNER": "cmux-need-build-highmem"}, record=None, pools=pools),
            [("CMUX_CHANNEL_X86_64_RUNNER", target)])

    def test_the_watch_and_the_check_pass_the_variable(self) -> None:
        # Passed so a stale value is reported, never to route on it.
        for path, find in ((".github/workflows/ci-cloud-overflow-probe.yml", "runner_pools.py"),
                           (".github/workflows/ci-repo-variables.yml", "runner_pools.py --check")):
            workflow = yaml.safe_load((ROOT / path).read_text())
            steps = [s for job in workflow["jobs"].values() for s in job.get("steps", [])
                     if find in str(s.get("run", ""))]
            self.assertTrue(steps, path)
            for step in steps:
                self.assertEqual(step["env"]["CI_LINUX_HOSTED_RUNNER"], "${{ vars.CI_LINUX_HOSTED_RUNNER }}", path)


class Schema(unittest.TestCase):
    def test_malformed_values_are_repaired_not_crashed_on(self) -> None:
        good, _ = runner_pools.reconcile({}, POOLS, dead_now=(), served_now=(), now=NOW)
        for raw in ('{"_dead":[]}', '{"_dead":{"blacksmith-32vcpu-ubuntu-2404":"2026-10-28T22:00:00"}}',
                    '{"_dead":{"blacksmith-32vcpu-ubuntu-2404":7}}', '{"linux":"ubuntu-24.04"}', '{"linux":3}',
                    '[]', '"x"', 'not json'):
            with self.subTest(raw=raw):
                current, dropped = runner_pools.parse_value(raw, POOLS)
                self.assertTrue(dropped)
                value, _ = runner_pools.reconcile(current, POOLS, dead_now=(), served_now=(), now=NOW)
                self.assertEqual({k: value[k] for k in POOLS}, {k: good[k] for k in POOLS})
                self.assertEqual(value["_dead"], {})

    def test_a_valid_value_round_trips(self) -> None:
        value, _ = runner_pools.reconcile({}, POOLS, dead_now={"blacksmith-6vcpu-macos-26"}, served_now=(), now=NOW)
        current, dropped = runner_pools.parse_value(runner_pools.render(value), POOLS)
        self.assertEqual(dropped, [])
        self.assertEqual(runner_pools.render(current), runner_pools.render(value))

    def test_value_problems(self) -> None:
        value, _ = runner_pools.reconcile({}, POOLS, dead_now=(), served_now=(), now=NOW)
        self.assertEqual(runner_pools.value_problems(value, POOLS), [])
        self.assertTrue(runner_pools.value_problems({**value, "linux": "ubuntu-24.04"}, POOLS))
        missing = dict(value)
        del missing["macos_26"]
        self.assertTrue(runner_pools.value_problems(missing, POOLS))


class Main(BlacksmithFailover, unittest.TestCase):
    class Api:
        def __init__(self, snapshot):
            self._snapshot = snapshot

        def snapshot(self, *, now):
            return self._snapshot

    class Switch:
        def __init__(self, variables=None):
            self.writes = []
            self.variables = dict(variables or {})

        def get_variable(self, name):
            return self.variables.get(name)

        def set_variable(self, name, value):
            self.writes.append((name, value))
            self.variables[name] = value

    def test_the_2026_11_18_pass_moves_linux_16_to_a_live_member(self) -> None:
        # The live RUNNER_POOLS at 01:18:46Z and a probe pass over every x64 size, with the declared pools.
        live = json.dumps({"_dead": {"blacksmith-16vcpu-ubuntu-2404": "2026-11-18T01:18:46Z",
                                     "blacksmith-4vcpu-ubuntu-2404": "2026-11-18T01:18:46Z"},
                           "_updated": "2026-11-18T01:18:46Z",
                           "linux": "blacksmith-4vcpu-ubuntu-2404", "linux_16": "blacksmith-32vcpu-ubuntu-2404",
                           "linux_2": "blacksmith-2vcpu-ubuntu-2404", "linux_32": "blacksmith-32vcpu-ubuntu-2404",
                           "linux_4": "blacksmith-4vcpu-ubuntu-2404", "linux_8": "blacksmith-8vcpu-ubuntu-2404"})
        now = dt.datetime(2026, 11, 18, 1, 28, 46, tzinfo=dt.timezone.utc)
        switch = self.Switch({runner_pools.HEALTH_VARIABLE: json.dumps(health({
            "blacksmith-4vcpu-ubuntu-2404": "stalled", "blacksmith-16vcpu-ubuntu-2404": "stalled",
            "blacksmith-2vcpu-ubuntu-2404": "started", "blacksmith-8vcpu-ubuntu-2404": "started",
            "blacksmith-32vcpu-ubuntu-2404": "stalled"}, checked=now))})
        self.assertEqual(runner_pools.main([], {"RUNNER_POOLS": live}, api=self.Api(fresh_snapshot(now)), switch=switch,
                                           now=now), 0)
        value = json.loads(switch.writes[0][1])
        self.assertEqual(value["linux_16"], "cmux-linux-16vcpu")
        # linux_32 is [32, 16] vCPU, both stalled: it moves to the live 16 vCPU tier label. cmux-linux-32vcpu left
        # its members on 2026-12-09: no runner carried it and a job waited 252 min on it (RFD 0106, RFD 0185).
        self.assertEqual(value["linux_32"], "cmux-linux-16vcpu")
        self.assertIn("blacksmith-32vcpu-ubuntu-2404", value["_dead"])
        # linux is [4, 16] vCPU, both stalled: it moves to the live tier label of its first size, inside its members.
        self.assertEqual(value["linux"], "cmux-linux-4vcpu")
        # The next pass keeps it. It rewrites the variable only to refresh the dead marks' times.
        again = self.Switch(switch.variables)
        self.assertEqual(runner_pools.main([], {"RUNNER_POOLS": switch.writes[0][1]},
                                           api=self.Api(fresh_snapshot(now + dt.timedelta(minutes=1))),
                                           switch=again, now=now + dt.timedelta(minutes=1)), 0)
        kept = json.loads(dict(again.writes).get("RUNNER_POOLS", switch.writes[0][1]))
        self.assertEqual((kept["linux_16"], kept["linux_32"]),
                         ("cmux-linux-16vcpu", "cmux-linux-16vcpu"))
        self.assertEqual(runner_pools.main(["--check"], {"RUNNER_POOLS": switch.writes[0][1],
                                                         "LINUX_RUNNER": value["linux"]}), 0)

    def test_a_stalled_size_flips_linux_once(self) -> None:
        switch = self.Switch({runner_pools.HEALTH_VARIABLE: json.dumps(health({
            "blacksmith-4vcpu-ubuntu-2404": "stalled", "blacksmith-16vcpu-ubuntu-2404": "started"})),
            "LINUX_RUNNER": "blacksmith-4vcpu-ubuntu-2404"})
        with tempfile.TemporaryDirectory() as tmp:
            env = {"RUNNER_POOLS": "", "GITHUB_STEP_SUMMARY": f"{tmp}/summary"}
            self.assertEqual(runner_pools.main([], env, api=self.Api(RECORDED), switch=switch, now=NOW), 0)
        [(name, raw), mirrored] = switch.writes
        self.assertEqual(name, "RUNNER_POOLS")
        self.assertEqual(json.loads(raw)["linux"], "cmux-linux-4vcpu")
        # LINUX_RUNNER leaves the stalled size with the pool.
        self.assertEqual(mirrored, ("LINUX_RUNNER", "cmux-linux-4vcpu"))

    def test_linux_runner_on_a_size_outside_the_set_follows_the_pool(self) -> None:
        # 2026-10-31: RUNNER_POOLS.linux was live but LINUX_RUNNER still named a size outside the pool
        # (then the stalled 4 vCPU size; since the pool went smallest first, 32 vCPU).
        pools = {"linux": "blacksmith-4vcpu-ubuntu-2404"}
        current, _ = runner_pools.parse_value(json.dumps(pools), runner_pools.load_pools())
        value, _ = runner_pools.reconcile(current, runner_pools.load_pools(), dead_now=(), served_now=(), now=NOW)
        env = {"RUNNER_POOLS": runner_pools.render(value)}
        switch = self.Switch({"LINUX_RUNNER": "blacksmith-32vcpu-ubuntu-2404"})
        self.assertEqual(runner_pools.main([], env, api=self.Api(None), switch=switch, now=NOW), 0)
        self.assertEqual(switch.writes, [("LINUX_RUNNER", "blacksmith-4vcpu-ubuntu-2404")])

    def test_linux_runner_is_left_to_the_overflow_switch_and_to_a_deliberate_value(self) -> None:
        value = {"linux": "blacksmith-32vcpu-ubuntu-2404"}
        record = '{"changed": {"LINUX_RUNNER": {"was": "blacksmith-32vcpu-ubuntu-2404"}}}'
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": "x"}, record=record), [])
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": "glaeda-std-xcode-26.6"}, record=None), [])
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": None}, record=None),
                         [("LINUX_RUNNER", "blacksmith-32vcpu-ubuntu-2404")])
        self.assertEqual(runner_pools.mirror_writes(value, {"LINUX_RUNNER": "blacksmith-32vcpu-ubuntu-2404"},
                                                    record=None), [])

    def test_unreadable_evidence_keeps_the_dead_marks(self) -> None:
        # Watch run 41279880300 (2026-11-01 06:12-06:23Z): every App-token read returned 403 (the job
        # listing, the janitor snapshot, CI_CLOUD_LABEL_HEALTH), the 32 vCPU mark passed DEAD_TTL with no
        # evidence about it, and RUNNER_POOLS.linux went from 16 back to the stalled 32 vCPU size.
        # Unknown stays unknown: the mark is kept and the pool stays where it was. The sizes come from the
        # declared pool (its first member dead, the pool on its second), whatever order it lists them in.
        marked = runner_pools.iso(NOW - runner_pools.DEAD_TTL - dt.timedelta(minutes=10))
        pools = runner_pools.load_pools()
        first, second = runner_pools.members(pools["linux"])[:2]
        # Every pool on its first member that is not the dead one (linux_4 lists the same 4 vCPU size first).
        held = {name: next(m for m in runner_pools.members(spec) if m != first and not runner_pools.unproven(m, {}))
                for name, spec in pools.items()}
        held["linux"] = second
        held["_dead"] = {first: marked}
        held["_updated"] = marked

        class Forbidden(self.Switch):
            def get_variable(self, name):
                raise RuntimeError(f"GET /actions/variables/{name} failed (403)")

        class NoSnapshot:
            def snapshot(self, *, now):
                raise RuntimeError("GET artifacts failed (403)")

        switch = Forbidden()
        env = {"RUNNER_POOLS": runner_pools.render(held)}
        self.assertEqual(runner_pools.main([], env, api=NoSnapshot(), switch=switch, now=NOW), 0)
        self.assertEqual(switch.writes, [])
        # The same with health that is only stale (the job's start value from 05:30Z) and no snapshot.
        stale = health({first: "stalled"}, checked=NOW - dt.timedelta(minutes=55))
        switch = self.Switch({runner_pools.HEALTH_VARIABLE: json.dumps(stale), "LINUX_RUNNER": second})
        self.assertEqual(runner_pools.main([], env, api=self.Api(None), switch=switch, now=NOW), 0)
        self.assertEqual(switch.writes, [])
        # A fresh snapshot is no evidence about a Linux size (it lists only macOS labels): still held.
        current, _ = runner_pools.parse_value(env["RUNNER_POOLS"], pools)
        covered = runner_pools.evidence_covers(None, RECORDED, pools, now=NOW)
        self.assertNotIn(first, covered)
        self.assertIn("blacksmith-6vcpu-macos-26", covered)
        value, lines = runner_pools.reconcile(current, pools, dead_now=(), served_now=(), now=NOW, covered=covered)
        self.assertEqual((value["linux"], value["_dead"]), (second, held["_dead"]))
        self.assertTrue(any("kept; no fresh evidence" in line for line in lines))
        # Fresh probe health that lists the dead size lets its expired mark go, as before.
        fresh = health({second: "started", first: "started"})
        covered = runner_pools.evidence_covers(fresh, None, pools, now=NOW)
        value, _ = runner_pools.reconcile(current, pools, dead_now=(), served_now=(), now=NOW, covered=covered)
        self.assertEqual((value["linux"], value["_dead"]), (first, {}))
        # Health that lists only the other size says nothing about the dead one: kept.
        covered = runner_pools.evidence_covers(health({second: "started"}), None, pools, now=NOW)
        value, _ = runner_pools.reconcile(current, pools, dead_now=(), served_now=(), now=NOW, covered=covered)
        self.assertEqual(value["linux"], second)

    def test_an_unreadable_linux_runner_is_not_overwritten(self) -> None:
        class Broken(self.Switch):
            def get_variable(self, name):
                if name == "LINUX_RUNNER":
                    raise RuntimeError("GET failed (502)")
                return super().get_variable(name)
        value, _ = runner_pools.reconcile({}, runner_pools.load_pools(), dead_now=(), served_now=(), now=NOW)
        switch = Broken()
        env = {"RUNNER_POOLS": runner_pools.render(value)}
        self.assertEqual(runner_pools.main([], env, api=self.Api(None), switch=switch, now=NOW), 0)
        self.assertEqual(switch.writes, [])

    def test_check_fails_while_linux_runner_is_outside_the_linux_pool(self) -> None:
        value, _ = runner_pools.reconcile({}, runner_pools.load_pools(), dead_now=(), served_now=(), now=NOW)
        env = {"RUNNER_POOLS": runner_pools.render(value)}
        self.assertEqual(runner_pools.main(["--check"], dict(env, LINUX_RUNNER="blacksmith-4vcpu-ubuntu-2404")), 0)
        self.assertEqual(runner_pools.main(["--check"], dict(env, LINUX_RUNNER="blacksmith-32vcpu-ubuntu-2404")), 1)
        self.assertEqual(runner_pools.main(["--check"], env), 1)
        self.assertEqual(runner_pools.main(["--check"], dict(env, LINUX_RUNNER="ubuntu-24.04",
                                                             CI_CLOUD_OVERFLOW_SAVED=SWITCHED_LINUX)), 0)
        # A record that left LINUX_RUNNER alone does not excuse it.
        self.assertEqual(runner_pools.main(["--check"], dict(env, LINUX_RUNNER="ubuntu-24.04",
                                                             CI_CLOUD_OVERFLOW_SAVED=MACOS_ONLY_RECORD)), 1)

    def test_a_macos_only_overflow_record_does_not_freeze_linux_runner_on_a_dead_member(self) -> None:
        # 2026-11-01: the record (04:23Z) changed only macOS variables; RUNNER_POOLS marked 32 vCPU dead at
        # 05:30Z and moved linux to 16 vCPU, but LINUX_RUNNER stayed on 32 and its jobs queued there.
        # The declared linux pool is now 4 then 16 vCPU (32 vCPU left it on 2026-11-01), so the dead member is 4.
        current, _ = runner_pools.parse_value(json.dumps({"linux": "blacksmith-4vcpu-ubuntu-2404"}),
                                              runner_pools.load_pools())
        value, _ = runner_pools.reconcile(current, runner_pools.load_pools(),
                                          dead_now={"blacksmith-4vcpu-ubuntu-2404"}, served_now=(), now=NOW)
        # No census this pass: the owned sized label is not proven live (2026-12-17), so linux takes the next
        # member that needs no proof, Blacksmith 16 vCPU.
        self.assertEqual(value["linux"], "blacksmith-16vcpu-ubuntu-2404")
        live = {"LINUX_RUNNER": "blacksmith-4vcpu-ubuntu-2404"}
        self.assertEqual(runner_pools.mirror_writes(value, live, record=MACOS_ONLY_RECORD),
                         [("LINUX_RUNNER", "blacksmith-16vcpu-ubuntu-2404")])
        # The switch's own change stays the switch's, and an unreadable record still defers everything.
        self.assertEqual(runner_pools.mirror_writes(value, live, record=SWITCHED_LINUX), [])
        self.assertEqual(runner_pools.mirror_writes(value, live, record="not json"), [])
        self.assertEqual(runner_pools.mirror_writes(value, live, record='{"since": "x"}'), [])
        env = {"RUNNER_POOLS": runner_pools.render(value)}
        switch = self.Switch({"LINUX_RUNNER": "blacksmith-4vcpu-ubuntu-2404",
                              "CI_CLOUD_OVERFLOW_SAVED": MACOS_ONLY_RECORD})
        self.assertEqual(runner_pools.main([], env, api=self.Api(None), switch=switch, now=NOW), 0)
        self.assertEqual(switch.writes, [("LINUX_RUNNER", "blacksmith-16vcpu-ubuntu-2404")])

    def test_the_repo_variable_check_hands_in_what_the_mirror_check_reads(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-repo-variables.yml").read_text())
        steps = [step for job in workflow["jobs"].values() for step in job.get("steps", [])
                 if "runner_pools.py --check" in str(step.get("run", ""))]
        self.assertTrue(steps)
        for step in steps:
            for name in (*runner_pools.MIRRORS, runner_pools.OVERFLOW_RECORD):
                self.assertEqual(step["env"].get(name), "${{ vars.%s }}" % name)

    def test_runner_pool_check_defers_once_for_a_new_declaration(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-repo-variables.yml").read_text())
        steps = [step for job in workflow["jobs"].values() for step in job.get("steps", [])]
        declaration = next(step for step in steps if step.get("id") == "declaration")
        check = next(step for step in steps if "runner_pools.py --check" in str(step.get("run", "")))
        self.assertIn("github.event_name == 'push' || github.event_name == 'schedule'", declaration["if"])
        self.assertIn("steps.declaration.outputs.pending != 'true'", check["if"])
        # Review of #30627: a depth-1 clone lacks event.before, so the diff must have it or call it pending.
        checkout = next(step for step in steps if step.get("name") == "Checkout")
        self.assertEqual(checkout["with"].get("fetch-depth"), 2)
        self.assertIn("BEFORE", declaration["env"])
        self.assertIn("SHA", declaration["env"])
        self.assertIn("check_runner_pool_declaration.sh", declaration["run"])
        declaration_script = (ROOT / "scripts/ci/check_runner_pool_declaration.sh").read_text()
        declaration_checker = (ROOT / "scripts/ci/check_runner_pool_declaration.py").read_text()
        self.assertIn("check_runner_pool_declaration.py", declaration_script)
        self.assertIn(".github/runners.json", declaration_checker)

    def test_runner_pool_declaration_history_failure_fails_closed(self) -> None:
        script = ROOT / "scripts/ci/check_runner_pool_declaration.sh"
        with tempfile.TemporaryDirectory() as tmp:
            fake_git = Path(tmp) / "git"
            fake_git.write_text("""#!/bin/sh
if [ "$1" = cat-file ]; then
  exit 128
fi
exit 0
""", encoding="utf-8")
            fake_git.chmod(0o755)
            output = Path(tmp) / "github-output"
            env = dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}", BEFORE="before", SHA="after",
                       RUNNER_POOLS="{}", GITHUB_OUTPUT=str(output))
            result = subprocess.run(["bash", str(script)], env=env, text=True,
                                    capture_output=True, check=False)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(output.exists())
            self.assertIn("push's previous commit is unavailable", result.stderr)

    def test_no_switch_token_and_a_correct_linux_runner_is_not_a_failure(self) -> None:
        # Review of #28864: with no token and the variables not handed in, the mirror is unknown, not unset.
        value, _ = runner_pools.reconcile({}, runner_pools.load_pools(), dead_now=(), served_now=(), now=NOW)
        env = {"RUNNER_POOLS": runner_pools.render(value)}
        self.assertEqual(runner_pools.main([], env, api=self.Api(None), switch=None, now=NOW), 0)
        env.update(LINUX_RUNNER=value["linux"], CI_CLOUD_OVERFLOW_SAVED="")
        self.assertEqual(runner_pools.main([], env, api=self.Api(None), switch=None, now=NOW), 0)

    def test_the_overflow_watch_hands_in_what_the_mirror_reads(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-cloud-overflow-probe.yml").read_text())
        steps = [step for job in workflow["jobs"].values() for step in job.get("steps", [])
                 if "python3 scripts/ci/runner_pools.py" in str(step.get("run", ""))]
        self.assertTrue(steps)
        for step in steps:
            for name in (*runner_pools.MIRRORS, runner_pools.OVERFLOW_RECORD):
                self.assertEqual(step["env"].get(name), "${{ vars.%s }}" % name)

    def test_nothing_changed_writes_nothing(self) -> None:
        switch = self.Switch({"LINUX_RUNNER": "blacksmith-4vcpu-ubuntu-2404"})
        env = {"RUNNER_POOLS": ""}
        runner_pools.main([], env, api=self.Api(RECORDED), switch=switch, now=NOW)
        env["RUNNER_POOLS"] = switch.writes[0][1]
        runner_pools.main([], env, api=self.Api(RECORDED), switch=switch, now=NOW + dt.timedelta(minutes=10))
        self.assertEqual(len(switch.writes), 1)

    def test_a_malformed_variable_is_rewritten(self) -> None:
        switch = self.Switch()
        self.assertEqual(runner_pools.main([], {"RUNNER_POOLS": '{"_dead":[]}'}, api=self.Api(None),
                                           switch=switch, now=NOW), 0)
        self.assertEqual(runner_pools.value_problems(json.loads(switch.writes[0][1]), runner_pools.load_pools()), [])

    def test_check_fails_on_an_unset_or_malformed_variable(self) -> None:
        self.assertEqual(runner_pools.main(["--check"], {"RUNNER_POOLS": ""}), 1)
        self.assertEqual(runner_pools.main(["--check"], {"RUNNER_POOLS": '{"_dead":[]}'}), 1)


class RawLabelVars(unittest.TestCase):
    """RAW_LABEL_VARS leave a dead label with the pools and go back when it recovers (2026-11-18: LINUX_BUILD_RUNNER
    and LINUX_RUNNER_DARWIN_CROSS stayed on a dead blacksmith-32vcpu-ubuntu-2404, about 1,706 jobs queued there)."""

    NOW = dt.datetime(2026, 11, 18, 4, 30, tzinfo=dt.timezone.utc)
    DEAD32 = "blacksmith-32vcpu-ubuntu-2404"
    LIVE16 = "blacksmith-16vcpu-ubuntu-2404"
    SIZES = ("blacksmith-2vcpu-ubuntu-2404", "blacksmith-4vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404",
             "blacksmith-16vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404")

    def switch(self, variables, stalled, now):
        states = {label: ("stalled" if label in stalled else "started") for label in self.SIZES}
        return Main.Switch({runner_pools.HEALTH_VARIABLE: json.dumps(health(states, checked=now)), **variables})

    def run_pass(self, switch, pools_value, now):
        from contextlib import redirect_stdout
        from io import StringIO
        out = StringIO()
        switch.variables[runner_pools.HEALTH_VARIABLE] = json.dumps(health(
            json.loads(switch.variables[runner_pools.HEALTH_VARIABLE])["labels"], checked=now))
        switch.writes.clear()
        with redirect_stdout(out):
            code = runner_pools.main([], {"RUNNER_POOLS": pools_value}, api=Main.Api(fresh_snapshot(now)), switch=switch,
                                     now=now)
        self.assertEqual(code, 0)
        written = dict(switch.writes)
        return written, json.loads(written.get("RUNNER_POOLS", pools_value)), out.getvalue()

    def outage(self):
        return self.switch({
            "LINUX_RUNNER": self.LIVE16,
            "LINUX_BUILD_RUNNER": self.DEAD32,
            "LINUX_RUNNER_DARWIN_CROSS": self.DEAD32,
            "CI_TRUSTED_RUNNER": "blacksmith-2vcpu-ubuntu-2404",
            "CI_COMPILE_CHECK_GATEWAY": "glaeda-gateway-xcode-26.6",
            "LINUX_ARM64_RUNNER": "ubuntu-24.04-arm",
        }, {self.DEAD32}, self.NOW)

    def test_a_dead_label_moves_the_variable_and_records_its_home(self) -> None:
        switch = self.outage()
        written, value, out = self.run_pass(switch, "", self.NOW)
        self.assertEqual(written["LINUX_BUILD_RUNNER"], self.LIVE16)
        self.assertEqual(written["LINUX_RUNNER_DARWIN_CROSS"], self.LIVE16)
        self.assertEqual(value[runner_pools.RAW_HOME_KEY], {
            "LINUX_BUILD_RUNNER": {"home": self.DEAD32, "to": self.LIVE16},
            "LINUX_RUNNER_DARWIN_CROSS": {"home": self.DEAD32, "to": self.LIVE16}})
        self.assertIn(f"::warning title=Runner pools::LINUX_BUILD_RUNNER: {self.DEAD32} -> {self.LIVE16}", out)
        self.assertIn(f"::warning title=Runner pools::LINUX_RUNNER_DARWIN_CROSS: {self.DEAD32} -> {self.LIVE16}", out)
        # The next pass, still dead, moves nothing and keeps the homes.
        again, kept, _ = self.run_pass(switch, runner_pools.render(value), self.NOW + dt.timedelta(minutes=10))
        self.assertEqual(set(again) - {"RUNNER_POOLS"}, set())
        self.assertEqual(kept[runner_pools.RAW_HOME_KEY], value[runner_pools.RAW_HOME_KEY])

    def test_recovery_moves_it_back_and_then_forgets_the_home(self) -> None:
        switch = self.outage()
        _, value, _ = self.run_pass(switch, "", self.NOW)
        later = self.NOW + dt.timedelta(minutes=10)
        switch.variables[runner_pools.HEALTH_VARIABLE] = json.dumps(health({label: "started" for label in self.SIZES}))
        written, value, out = self.run_pass(switch, runner_pools.render(value), later)
        self.assertNotIn(self.DEAD32, value["_dead"])
        self.assertEqual(written["LINUX_BUILD_RUNNER"], self.DEAD32)
        self.assertEqual(written["LINUX_RUNNER_DARWIN_CROSS"], self.DEAD32)
        self.assertIn(f"LINUX_BUILD_RUNNER: {self.LIVE16} -> {self.DEAD32} ({self.DEAD32} takes jobs again", out)
        written, value, _ = self.run_pass(switch, runner_pools.render(value), later + dt.timedelta(minutes=10))
        self.assertNotIn(runner_pools.RAW_HOME_KEY, value)
        self.assertEqual(set(written) - {"RUNNER_POOLS"}, set())

    def test_the_tui_fat_runner_leaves_a_dead_size_with_the_pools(self) -> None:
        # 2026-12-14: CMUX_TUI_FAT_RUNNER, read ahead of RUNNER_POOLS.linux_32 by feat-cmux-next's fat-LTO legs, stayed
        # on blacksmith-32vcpu-ubuntu-2404 while that size was dead: no writer moved it.
        switch = self.outage()
        switch.variables["CMUX_TUI_FAT_RUNNER"] = self.DEAD32
        written, value, out = self.run_pass(switch, "", self.NOW)
        self.assertEqual(written.get("CMUX_TUI_FAT_RUNNER"), self.LIVE16)
        self.assertEqual(value[runner_pools.RAW_HOME_KEY]["CMUX_TUI_FAT_RUNNER"], {"home": self.DEAD32, "to": self.LIVE16})
        self.assertIn(f"::warning title=Runner pools::CMUX_TUI_FAT_RUNNER: {self.DEAD32} -> {self.LIVE16}", out)
        self.assertEqual(runner_pools.RAW_LABEL_MIN_VCPU["CMUX_TUI_FAT_RUNNER"], 8)

    def test_a_variable_on_a_live_label_is_never_touched(self) -> None:
        switch = self.outage()
        written, value, _ = self.run_pass(switch, "", self.NOW)
        for name in ("CI_TRUSTED_RUNNER", "CI_COMPILE_CHECK_GATEWAY", "LINUX_ARM64_RUNNER", "CI_CONTROL_RUNNER"):
            self.assertNotIn(name, written)
            self.assertNotIn(name, value[runner_pools.RAW_HOME_KEY])

    def test_a_variable_set_by_hand_to_a_non_pool_value_is_left_alone(self) -> None:
        switch = self.outage()
        _, value, _ = self.run_pass(switch, "", self.NOW)
        switch.variables["LINUX_BUILD_RUNNER"] = "ubuntu-24.04"
        written, value, out = self.run_pass(switch, runner_pools.render(value), self.NOW + dt.timedelta(minutes=10))
        self.assertNotIn("LINUX_BUILD_RUNNER", written)
        self.assertNotIn("LINUX_BUILD_RUNNER", value[runner_pools.RAW_HOME_KEY])
        self.assertIn("LINUX_BUILD_RUNNER=ubuntu-24.04 was set by hand", out)
        # Nor is one a person set to another live pool size, even once its old home recovers.
        switch.variables["LINUX_RUNNER_DARWIN_CROSS"] = "blacksmith-8vcpu-ubuntu-2404"
        switch.variables[runner_pools.HEALTH_VARIABLE] = json.dumps(health({label: "started" for label in self.SIZES}))
        written, value, _ = self.run_pass(switch, runner_pools.render(value), self.NOW + dt.timedelta(minutes=20))
        self.assertEqual(set(written) - {"RUNNER_POOLS"}, set())
        self.assertNotIn(runner_pools.RAW_HOME_KEY, value)

    def test_a_variable_the_overflow_switch_changed_is_left_to_it(self) -> None:
        switch = self.outage()
        switch.variables[runner_pools.OVERFLOW_RECORD] = json.dumps(
            {"changed": {"LINUX_BUILD_RUNNER": {"before": self.DEAD32, "after": self.LIVE16}}})
        written, value, _ = self.run_pass(switch, "", self.NOW)
        self.assertNotIn("LINUX_BUILD_RUNNER", written)
        self.assertEqual(written["LINUX_RUNNER_DARWIN_CROSS"], self.LIVE16)

    def test_an_unreadable_variable_is_not_moved(self) -> None:
        switch = self.outage()
        real = switch.get_variable

        def get_variable(name):
            if name == "LINUX_BUILD_RUNNER":
                raise RuntimeError("GitHub API GET (502)")
            return real(name)

        switch.get_variable = get_variable
        written, _, _ = self.run_pass(switch, "", self.NOW)
        self.assertNotIn("LINUX_BUILD_RUNNER", written)
        self.assertEqual(written["LINUX_RUNNER_DARWIN_CROSS"], self.LIVE16)

    def test_the_substitute_is_the_same_image_largest_live_size_at_most_the_dead_one(self) -> None:
        pools = runner_pools.load_pools()
        self.assertEqual(runner_pools.raw_substitute(self.DEAD32, {self.DEAD32}, pools), self.LIVE16)
        self.assertEqual(runner_pools.raw_substitute(self.DEAD32, {self.DEAD32, self.LIVE16}, pools),
                         "blacksmith-8vcpu-ubuntu-2404")
        # Nothing smaller is live: the next size up.
        self.assertEqual(runner_pools.raw_substitute("blacksmith-2vcpu-ubuntu-2404", {"blacksmith-2vcpu-ubuntu-2404"},
                                                     pools), "blacksmith-4vcpu-ubuntu-2404")
        self.assertIsNone(runner_pools.raw_substitute(self.DEAD32, set(self.SIZES), pools))
        self.assertIsNone(runner_pools.raw_substitute("blacksmith-6vcpu-macos-26", set(), pools))

    def test_the_tree_build_variables_never_move_below_eight_vcpu(self) -> None:
        # 2026-11-18 13:31Z: LINUX_BUILD_RUNNER and LINUX_RUNNER_DARWIN_CROSS had moved to 2 vCPU, where the fat-LTO
        # tree build legs were SIGKILLed out of memory.
        pools = runner_pools.load_pools()
        small = {"blacksmith-2vcpu-ubuntu-2404", "blacksmith-4vcpu-ubuntu-2404"}
        dead = set(self.SIZES) - small
        self.assertEqual(runner_pools.raw_substitute(self.DEAD32, dead, pools), "blacksmith-4vcpu-ubuntu-2404")
        self.assertIsNone(runner_pools.raw_substitute(self.DEAD32, dead, pools, 8))
        live = {"LINUX_BUILD_RUNNER": "blacksmith-2vcpu-ubuntu-2404", "CI_CONTROL_RUNNER": "blacksmith-2vcpu-ubuntu-2404"}
        previous = {"LINUX_BUILD_RUNNER": {"home": "blacksmith-16vcpu-ubuntu-2404", "to": "blacksmith-2vcpu-ubuntu-2404"}}
        homes, lines = runner_pools.raw_homes(previous, live, dead, pools, owned=frozenset())
        # No size at or above 8 vCPU is live: it goes back home to wait there.
        self.assertEqual(homes["LINUX_BUILD_RUNNER"], {"home": "blacksmith-16vcpu-ubuntu-2404",
                                                       "to": "blacksmith-16vcpu-ubuntu-2404"})
        self.assertTrue(any("below its 8 vCPU floor" in line for line in lines), lines)
        value = {runner_pools.DEAD_KEY: {label: "2026-11-18T13:31:07Z" for label in dead},
                 runner_pools.RAW_HOME_KEY: homes}
        self.assertEqual(runner_pools.raw_writes(value, live, owned=frozenset()),
                         [("LINUX_BUILD_RUNNER", "blacksmith-16vcpu-ubuntu-2404", "blacksmith-2vcpu-ubuntu-2404",
                           "blacksmith-16vcpu-ubuntu-2404 is dead")])
        # 8 vCPU live again: it takes that, not 2.
        homes, _ = runner_pools.raw_homes(previous, live, dead - {"blacksmith-8vcpu-ubuntu-2404"}, pools,
                                          owned=frozenset())
        self.assertEqual(homes["LINUX_BUILD_RUNNER"]["to"], "blacksmith-8vcpu-ubuntu-2404")

    def test_the_pinned_spill_path_makes_the_same_moves(self) -> None:
        # Production once ran main() through the pinned spill: a switch that records writes, then the spill re-parses
        # the recorded RUNNER_POOLS (parse_value()) and writes mirror_writes() over _live() itself.
        switch = self.outage()
        self.run_pass(switch, "", self.NOW)
        recorded = dict(switch.writes)
        value, dropped = runner_pools.parse_value(recorded["RUNNER_POOLS"], runner_pools.load_pools())
        self.assertEqual(dropped, [])
        self.assertIn(runner_pools.RAW_HOME_KEY, value)
        for name in ("LINUX_BUILD_RUNNER", "LINUX_RUNNER_DARWIN_CROSS"):
            switch.variables[name] = self.DEAD32  # the recorder never wrote them
        live, record, readable = runner_pools._live(switch, {})
        self.assertTrue(readable)
        writes = dict(runner_pools.mirror_writes(value, live, record=record))
        self.assertEqual((writes["LINUX_BUILD_RUNNER"], writes["LINUX_RUNNER_DARWIN_CROSS"]),
                         (self.LIVE16, self.LIVE16))

    def test_malformed_homes_are_dropped(self) -> None:
        pools = runner_pools.load_pools()
        for bad in ([], {"LINUX_BUILD_RUNNER": "x"}, {"NOT_A_RAW_VAR": {"home": self.DEAD32, "to": self.LIVE16}},
                    {"LINUX_BUILD_RUNNER": {"home": "blacksmith-6vcpu-macos-26", "to": self.LIVE16}}):
            value, dropped = runner_pools.parse_value(json.dumps({runner_pools.RAW_HOME_KEY: bad}), pools)
            self.assertNotIn(runner_pools.RAW_HOME_KEY, value)
            self.assertTrue(dropped)

    def test_every_variable_a_main_workflow_reads_ahead_of_a_linux_label_is_covered(self) -> None:
        # The detector for this class: `vars.X || ...` in an expression that falls back to a Blacksmith Linux label
        # or a Linux pool. A new such variable must join RAW_LABEL_VARS (or be the mirror or a routing record).
        # CI_OVERFLOW_LINUX is the overflow switch (tests/test_ci_overflow_switch_routes.py): the watchdog sets it to
        # an overflow label or deletes it, and runner_pools never moves it.
        pattern = re.compile(r"vars\.([A-Z0-9_]+) \|\|")
        # 'cmux-linux' too: Blacksmith Linux literals are retired (Leo, 2026-11-29), so the owned label is the fallback.
        linux = re.compile(r"blacksmith-\d+vcpu-ubuntu|RUNNER_POOLS\)\.(?:linux|promotion)|'cmux-linux'")
        exempt = {*runner_pools.MIRRORS, runner_pools.VARIABLE, runner_pools.OVERFLOW_RECORD, "CI_OVERFLOW_LINUX",
                  "CI_GATE_LINUX"}  # both held by the overflow watchdog, not a raw dead-label var
        found = set()
        for path in sorted((ROOT / ".github").rglob("*.y*ml")):
            for line in path.read_text(encoding="utf-8").splitlines():
                if linux.search(line):
                    found |= {name for name in pattern.findall(line) if not name.startswith("MACOS_")}
        self.assertTrue(found)
        self.assertEqual(sorted(found - exempt - set(runner_pools.RAW_LABEL_VARS)), [])
        self.assertFalse([name for name in runner_pools.RAW_LABEL_VARS if "MACOS" in name])



class TruncatedSnapshot(BlacksmithFailover, unittest.TestCase):
    def test_a_truncated_snapshot_is_no_snapshot_evidence(self) -> None:
        # A janitor sweep that listed part of the queue (queue_janitor.listing_state()) undercounts every pool.
        stalled = copy.deepcopy(RECORDED)
        stalled["pools"]["blacksmith-6vcpu-macos-26"].update(queued=3, running=0, oldest_queued_minutes=30)
        stalled["label_started"] = {}
        dead, _, _ = runner_pools.label_evidence(None, stalled, now=NOW)
        self.assertEqual(dead, {"blacksmith-6vcpu-macos-26"})
        dead, started, notes = runner_pools.label_evidence(None, dict(stalled, truncated=True), now=NOW)
        self.assertEqual((dead, started), (set(), set()))
        self.assertTrue(any("truncated" in note for note in notes))

    def test_a_truncated_snapshot_still_supplies_its_recent_starts(self) -> None:
        # 2026-11-18 14:14Z: the snapshot was truncated (the queue outgrew one sweep), the writer dropped all of it,
        # and with the probes alone (every x64 size but 2 vCPU stalled under the vCPU cap) every Linux pool went
        # to the 2 vCPU release valve, while its label_started showed 4 and 8 vCPU starting jobs minutes before.
        four, eight = "blacksmith-4vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404"
        sixteen, thirty_two = "blacksmith-16vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404"
        two = "blacksmith-2vcpu-ubuntu-2404"
        snapshot = copy.deepcopy(RECORDED)
        snapshot["generated_at"] = runner_pools.iso(NOW - dt.timedelta(minutes=1))
        snapshot["truncated"] = True
        # Its counts are partial: a queue they show must not mark anything dead.
        snapshot["pools"]["blacksmith-6vcpu-macos-26"].update(queued=3, running=0, oldest_queued_minutes=30)
        snapshot["label_started"] = {four: runner_pools.iso(NOW - dt.timedelta(minutes=2)),
                                     eight: runner_pools.iso(NOW - dt.timedelta(minutes=1))}
        probes = health({two: "started", four: "stalled", eight: "stalled", sixteen: "stalled",
                         thirty_two: "stalled"})
        dead, started, _ = runner_pools.label_evidence(probes, snapshot, now=NOW)
        # Its starts count; the probe's stalls do not (#46302): a partial snapshot cannot tell a dead size from
        # one the vCPU cap keeps full, so they mark nothing dead.
        self.assertEqual(dead, set())
        self.assertTrue({four, eight} <= started)
        self.assertNotIn("blacksmith-6vcpu-macos-26", dead)
        pools = runner_pools.load_pools()
        covered = runner_pools.evidence_covers(probes, snapshot, pools, now=NOW)
        current = {"_dead": {four: runner_pools.iso(NOW - dt.timedelta(minutes=10)),
                             eight: runner_pools.iso(NOW - dt.timedelta(minutes=10))}}
        value, _ = runner_pools.reconcile(current, pools, dead_now=dead, served_now=started, now=NOW, covered=covered)
        self.assertEqual((value["linux"], value["linux_8"], value["linux_16"]), (four, eight, sixteen))
        self.assertNotEqual(value["linux_32"], two)


class CapBound(BlacksmithFailover, unittest.TestCase):
    """Blacksmith caps the org on vCPUs at once. A size that keeps starting jobs is serving however long a probe
    waits there, and a size the cap starves moves its jobs down in size, never up (2026-11-17)."""

    FOUR, EIGHT = "blacksmith-4vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404"
    SIXTEEN, THIRTY_TWO = "blacksmith-16vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404"

    def snapshot(self, starts):
        snapshot = copy.deepcopy(RECORDED)
        snapshot["generated_at"] = runner_pools.iso(NOW - dt.timedelta(minutes=1))
        snapshot["label_started"] = {label: runner_pools.iso(NOW - age) for label, age in starts.items()}
        return snapshot

    def test_a_probe_stall_on_a_size_that_keeps_starting_jobs_marks_it_serving(self) -> None:
        # 02:00:26Z on 2026-11-18: both probes waited out their 5 minutes under the cap, and RUNNER_POOLS marked
        # 4 vCPU dead while it had completed 11 jobs and ran 6 since 01:05Z.
        both_stalled = health({self.FOUR: "stalled", self.SIXTEEN: "stalled"})
        snapshot = self.snapshot({self.FOUR: dt.timedelta(minutes=2)})
        dead, started, _ = runner_pools.label_evidence(both_stalled, snapshot, now=NOW)
        self.assertNotIn(self.FOUR, dead)
        self.assertIn(self.FOUR, started)
        self.assertIn(self.SIXTEEN, dead)
        # A start older than RECENT_START is no longer evidence: the probe's stall stands.
        old = self.snapshot({self.FOUR: runner_pools.RECENT_START + dt.timedelta(minutes=5)})
        dead, _, _ = runner_pools.label_evidence(both_stalled, old, now=NOW)
        self.assertIn(self.FOUR, dead)
        # And a mark already on the serving size clears on the next pass.
        pools = runner_pools.load_pools()
        current = {"_dead": {self.FOUR: runner_pools.iso(NOW - dt.timedelta(minutes=5)),
                             self.SIXTEEN: runner_pools.iso(NOW - dt.timedelta(minutes=5))}}
        dead, started, _ = runner_pools.label_evidence(both_stalled, snapshot, now=NOW)
        value, _ = runner_pools.reconcile(current, pools, dead_now=dead, served_now=started, now=NOW,
                                          covered=runner_pools.evidence_covers(both_stalled, snapshot, pools, now=NOW))
        self.assertEqual(set(value["_dead"]), {self.SIXTEEN})
        self.assertEqual(value["linux"], self.FOUR)

    def test_linux_16_moves_down_to_8_vcpu_not_up_to_32(self) -> None:
        # 00:00-00:48Z on 2026-11-17: 32 vCPU started 1 of 282 jobs while linux_16 named it.
        pools = runner_pools.load_pools()
        value, _ = runner_pools.reconcile({}, pools, dead_now={self.SIXTEEN}, served_now={self.FOUR}, now=NOW)
        # The tier label of the dead size (RFD 0106) is a live member right after it, so it is the next stop.
        self.assertEqual(value["linux_16"], "cmux-linux-16vcpu")
        self.assertEqual(value["linux_32"], self.THIRTY_TWO)
        value, _ = runner_pools.reconcile({}, pools, dead_now={self.EIGHT}, served_now={self.FOUR}, now=NOW)
        self.assertEqual(value["linux_8"], "cmux-linux-8vcpu")

    def test_every_linux_pool_fails_over_down_in_size_first(self) -> None:
        # The detector: a declared pool that lists a larger failover before a smaller one is a spec problem.
        for name, spec in runner_pools.load_pools().items():
            with self.subTest(pool=name):
                self.assertIsNone(runner_pools.grows_before_shrinking(runner_pools.members(spec)))
        grows = {"x": {"why": "x", "members": [self.SIXTEEN, self.THIRTY_TWO, self.EIGHT]}}
        self.assertIn("lists blacksmith-8vcpu-ubuntu-2404 after a larger failover",
                      "\n".join(runner_pools.spec_problems(grows)))
        self.assertIsNone(runner_pools.grows_before_shrinking([self.SIXTEEN, self.EIGHT, self.FOUR, self.THIRTY_TWO]))
        self.assertEqual(runner_pools.grows_before_shrinking([self.SIXTEEN, self.FOUR, self.EIGHT]), self.EIGHT)
        # Only Blacksmith Linux pools of one family: macOS and mixed lists keep their declared order.
        self.assertIsNone(runner_pools.grows_before_shrinking(["blacksmith-6vcpu-macos-26", "blacksmith-12vcpu-macos-26"]))



class RefusedRead(BlacksmithFailover, unittest.TestCase):
    """A refused snapshot read is asked once more with the workflow token (2026-11-18 11:18Z: the cmux-bot read
    token got 403, the writer judged on the probe alone, and every Linux pool went to the 2 vCPU release valve)."""

    FOUR, EIGHT = "blacksmith-4vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404"
    SIXTEEN, THIRTY_TWO = "blacksmith-16vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404"
    TWO = "blacksmith-2vcpu-ubuntu-2404"

    class Refused:
        def snapshot(self, *, now):
            raise RuntimeError("HTTP Error 403: Forbidden")

    def pass_with(self, fallback):
        # The 11:18Z probe: 2 vCPU started, every other size waited out its minutes behind the vCPU cap.
        switch = Main.Switch({runner_pools.HEALTH_VARIABLE: json.dumps(health({
            self.TWO: "started", self.FOUR: "stalled", self.EIGHT: "stalled", self.SIXTEEN: "stalled",
            self.THIRTY_TWO: "stalled"}))})
        self.assertEqual(runner_pools.main([], {"RUNNER_POOLS": ""}, api=self.Refused(), switch=switch, now=NOW,
                                           **({"fallback": fallback} if fallback is not None else {})), 0)
        return json.loads(switch.writes[0][1])

    def test_the_fallback_snapshot_keeps_serving_sizes_live(self) -> None:
        snapshot = copy.deepcopy(RECORDED)
        snapshot["generated_at"] = runner_pools.iso(NOW - dt.timedelta(minutes=1))
        snapshot["label_started"] = {label: runner_pools.iso(NOW - dt.timedelta(minutes=2))
                                     for label in (self.FOUR, self.EIGHT, self.SIXTEEN, self.THIRTY_TWO)}
        value = self.pass_with(Main.Api(snapshot))
        self.assertEqual(value["_dead"], {})
        self.assertEqual((value["linux"], value["linux_8"], value["linux_16"], value["linux_32"]),
                         (self.FOUR, self.EIGHT, self.SIXTEEN, self.THIRTY_TWO))

    class Counting:
        """A fallback reader that records each read and answers with a fixed result (or raises it)."""

        def __init__(self, result):
            self.result = result
            self.calls = 0

        def snapshot(self, *, now):
            self.calls += 1
            if isinstance(self.result, Exception):
                raise self.result
            return self.result

    def main_output(self, fallback):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            value = self.pass_with(fallback)
        return value, out.getvalue()

    def test_a_refused_fallback_still_judges_on_the_probe(self) -> None:
        fallback = self.Counting(RuntimeError("HTTP Error 403: Forbidden"))
        value, out = self.main_output(fallback)
        self.assertEqual(fallback.calls, 1)
        # Every x64 size but 2 vCPU stalled with no snapshot: a probe stall marks a size dead only beside a fresh
        # janitor snapshot (#46302), so nothing is marked dead, which is what squeezed every Linux pool
        # to 2 vCPU at 11:18Z. linux_16 keeps its 16 vCPU member either way (#46366).
        self.assertEqual(value["_dead"], {})
        self.assertEqual(value["linux"], self.FOUR)
        self.assertEqual(value["linux_16"], self.SIXTEEN)
        self.assertIn("judging on the probe alone", out)

    def test_a_fallback_with_no_snapshot_warns_it_judges_on_the_probe(self) -> None:
        # GitHub.snapshot() returns None (no trusted snapshot artifact) without raising: that is not a read.
        fallback = self.Counting(None)
        value, out = self.main_output(fallback)
        self.assertEqual(fallback.calls, 1)
        self.assertEqual(value["_dead"], {})
        self.assertEqual(value["linux"], self.FOUR)
        self.assertEqual(value["linux_16"], self.SIXTEEN)
        self.assertIn("judging on the probe alone", out)
        self.assertNotIn("janitor snapshot read with the fallback token", out)

    def test_the_fallback_reader_is_built_from_the_workflow_token(self) -> None:
        # The workflow passes GH_TOKEN (the cmux-bot read token) and GH_FALLBACK_TOKEN (github.token).
        built = []
        real = runner_pools.pr_runner_pool.GitHub

        class Recording:
            def __init__(self, token, repo):
                built.append((token, repo))

            def snapshot(self, *, now):
                return None

        switch = Main.Switch({runner_pools.HEALTH_VARIABLE: json.dumps(health({self.TWO: "started"}))})
        env = {"RUNNER_POOLS": "", "GH_TOKEN": "bot-token", "GH_FALLBACK_TOKEN": "workflow-token",
               "GH_REPO": "manaflow-ai/cmux"}
        runner_pools.pr_runner_pool.GitHub = Recording
        try:
            with contextlib.redirect_stdout(io.StringIO()):
                runner_pools.main([], env, api=self.Refused(), switch=switch, now=NOW)
            self.assertEqual(built, [("workflow-token", "manaflow-ai/cmux")])
            # The same token twice is no fallback: nothing more is built.
            built.clear()
            with contextlib.redirect_stdout(io.StringIO()):
                runner_pools.main([], {**env, "GH_FALLBACK_TOKEN": "bot-token"}, api=self.Refused(), switch=switch,
                                  now=NOW)
            self.assertEqual(built, [])
        finally:
            runner_pools.pr_runner_pool.GitHub = real


RUNG = "cmux-freestyle-linux-x64"


def gates(as_of, queues):
    # What cmuxterm-hq's ci_dash writes to CI_FLEET_GATES (fleet_gates_body(), cmuxterm-hq#30170).
    return {"version": 2, "as_of": runner_pools.iso(as_of), "labels": {},
            "queues": {label: {"queued": queued, "oldest_queued_s": seconds} for label, (queued, seconds) in queues.items()}}


class FleetGates(unittest.TestCase):
    """A full Freestyle rung is seen from CI_FLEET_GATES (60-120 s fresh), not only the 10-20 min old snapshot."""

    def test_only_a_fresh_reading_of_an_owned_lead_counts(self) -> None:
        reading = gates(NOW - dt.timedelta(minutes=1), {RUNG: (5, 150), "blacksmith-2vcpu-ubuntu-2404": (9, 900)})
        as_of, queues = runner_pools.gates_queues(reading, now=NOW)
        self.assertEqual(as_of, NOW - dt.timedelta(minutes=1))
        self.assertEqual(queues, {RUNG: (5, 2.5)})
        for when in (NOW - runner_pools.FLEET_GATES_MAX_AGE - dt.timedelta(seconds=1), NOW + dt.timedelta(minutes=2)):
            with self.subTest(when=when):
                self.assertEqual(runner_pools.gates_queues(gates(when, {RUNG: (5, 150)}), now=NOW), (None, {}))
        for bad in (None, {}, {"as_of": "x", "queues": {}}, {"as_of": runner_pools.iso(NOW), "queues": []},
                    gates(NOW, {RUNG: ("many", 150)})):
            with self.subTest(bad=bad):
                self.assertEqual(runner_pools.gates_queues(bad, now=NOW)[1], {})

    def test_a_sibling_label_queue_is_its_leads_queue(self) -> None:
        # 2026-12-09: three fat legs waited 100+ min on cmux-owned-build-x64 while the lead's own row read 41 s.
        lead, sibling = "cmux-fleet-linux-x64", "cmux-owned-build-x64"
        self.assertEqual(runner_pools.LEAD_SIBLINGS[lead], (sibling,))
        reading = gates(NOW - dt.timedelta(seconds=30), {sibling: (3, 6000)})
        reading["labels"] = {lead: {"queued": 1, "oldest_queued_s": 41, "busy": 59, "listening": 0}}
        self.assertEqual(runner_pools.gates_queues(reading, now=NOW)[1], {lead: (4, 100.0)})
        self.assertIn(lead, runner_pools.label_evidence(None, None, now=NOW, gates=reading)[0])
        quiet = gates(NOW - dt.timedelta(seconds=30), {sibling: (0, 0)})
        quiet["labels"] = reading["labels"]
        self.assertEqual(runner_pools.gates_queues(quiet, now=NOW)[1], {lead: (1, 41 / 60)})

    def test_the_gcp_label_is_read_from_labels_and_idle_runners_keep_it_live(self) -> None:
        # ci_dash writes the owned GCP label's live queue under "labels" (not "queues"), beside busy and listening.
        # With it, a 2 min wait marks the GCP label full within one reading, and a newer short wait clears the full
        # mark a 10-20 min old snapshot set.
        gcp = "cmux-fleet-linux-x64"

        def reading(seconds, *, listening=0, queues=None):
            value = gates(NOW - dt.timedelta(seconds=30), queues or {})
            value["labels"] = {gcp: {"queued": 3, "oldest_queued_s": seconds, "busy": 40, "listening": listening},
                               "glaeda-nightly-std-xcode-26.6": {"queued": 1, "oldest_queued_s": 900}}
            return value

        self.assertEqual(runner_pools.gates_queues(reading(150), now=NOW)[1], {gcp: (3, 2.5)})
        self.assertEqual(runner_pools.gates_queues(reading(150, queues={gcp: (1, 30)}), now=NOW)[1], {gcp: (1, 0.5)})
        self.assertIn(gcp, runner_pools.label_evidence(None, None, now=NOW, gates=reading(150))[0])
        self.assertNotIn(gcp, runner_pools.label_evidence(None, None, now=NOW, gates=reading(90))[0])
        idle = reading(600, listening=runner_pools.OWNED_IDLE_HEADROOM + 1)
        self.assertEqual(runner_pools.gates_queues(idle, now=NOW)[1], {gcp: (0, 0.0)})
        self.assertNotIn(gcp, runner_pools.label_evidence(None, None, now=NOW, gates=idle)[0])
        stale = dict(copy.deepcopy(RECORDED), generated_at=runner_pools.iso(NOW - dt.timedelta(minutes=15)),
                     label_started={})
        stale["pools"][gcp] = {"queued": 3, "running": 600, "reserved_queued": 0, "oldest_queued_minutes": 4,
                               "idle": 0}
        self.assertIn(gcp, runner_pools.label_evidence(None, stale, now=NOW)[0])
        self.assertNotIn(gcp, runner_pools.label_evidence(None, stale, now=NOW, gates=reading(10))[0])
        self.assertEqual(runner_pools.gates_due(reading(150), None, now=NOW), [gcp])

    def snapshot(self, oldest_minutes, *, generated=NOW - dt.timedelta(minutes=1)):
        snapshot = dict(copy.deepcopy(RECORDED), generated_at=runner_pools.iso(generated), label_started={})
        snapshot["pools"][RUNG] = {"queued": 5, "running": 40, "reserved_queued": 0,
                                   "oldest_queued_minutes": oldest_minutes}
        return snapshot

    def test_a_newer_reading_past_two_minutes_marks_the_rung_full(self) -> None:
        cutoff = runner_pools.OWNED_STALL_MINUTES * 60
        for seconds, full in ((cutoff - 30, False), (cutoff, True), (600, True)):
            with self.subTest(seconds=seconds):
                dead, started, notes = runner_pools.label_evidence(
                    None, self.snapshot(0), now=NOW, gates=gates(NOW - dt.timedelta(seconds=30), {RUNG: (5, seconds)}))
                self.assertEqual(RUNG in dead, full)
                self.assertNotIn(RUNG, started)
                self.assertEqual(any("CI_FLEET_GATES" in note for note in notes), full)
        # No snapshot (a refused read, an old one): the reading alone still marks it.
        for snapshot in (None, self.snapshot(0, generated=NOW - dt.timedelta(hours=2))):
            with self.subTest(snapshot=bool(snapshot)):
                dead, _, _ = runner_pools.label_evidence(None, snapshot, now=NOW, gates=gates(NOW, {RUNG: (5, 200)}))
                self.assertIn(RUNG, dead)

    def test_a_newer_short_wait_replaces_the_snapshots_full_and_an_older_reading_decides_nothing(self) -> None:
        full_snapshot = self.snapshot(5)
        self.assertIn(RUNG, runner_pools.label_evidence(None, full_snapshot, now=NOW)[0])
        dead, _, notes = runner_pools.label_evidence(None, full_snapshot, now=NOW, gates=gates(NOW, {RUNG: (1, 20)}))
        self.assertNotIn(RUNG, dead)
        self.assertTrue(any("not full" in note for note in notes))
        older = gates(NOW - dt.timedelta(minutes=2), {RUNG: (1, 20)})
        self.assertIn(RUNG, runner_pools.label_evidence(None, full_snapshot, now=NOW, gates=older)[0])
        older_full = gates(NOW - dt.timedelta(minutes=2), {RUNG: (5, 600)})
        self.assertNotIn(RUNG, runner_pools.label_evidence(None, self.snapshot(0), now=NOW, gates=older_full)[0])

    def test_a_fresh_reading_covers_the_rung(self) -> None:
        pools = runner_pools.load_pools()
        self.assertNotIn(RUNG, runner_pools.evidence_covers(None, None, pools, now=NOW))
        self.assertIn(RUNG, runner_pools.evidence_covers(None, None, pools, now=NOW, gates=gates(NOW, {RUNG: (0, 0)})))

    def test_main_reads_the_live_variable_and_moves_the_pools_past_a_full_rung(self) -> None:
        # GCP leads and is full too (its own snapshot wait), so the pools ride the rung until the gates show it full.
        gcp = "cmux-fleet-linux-x64"
        snapshot = self.snapshot(0)
        snapshot["pools"][gcp] = {"queued": 40, "running": 600, "reserved_queued": 0, "oldest_queued_minutes": 30,
                                  "idle": 0}
        # A recent start on the rung: a per-job label takes a pool only with one (runner_pools.PER_JOB_PROOF).
        snapshot["label_started"] = {RUNG: runner_pools.iso(NOW - dt.timedelta(minutes=5))}
        before = Main.Switch()
        self.assertEqual(runner_pools.main([], {}, api=Main.Api(snapshot), switch=before, now=NOW), 0)
        before_value = json.loads(dict(before.writes)["RUNNER_POOLS"])
        self.assertEqual(before_value["linux"], RUNG)
        after = Main.Switch({runner_pools.FLEET_GATES_VARIABLE: json.dumps(gates(NOW, {RUNG: (12, 240)}))})
        self.assertEqual(runner_pools.main([], {}, api=Main.Api(snapshot), switch=after, now=NOW), 0)
        value = json.loads(dict(after.writes)["RUNNER_POOLS"])
        self.assertIn(RUNG, value["_dead"])
        members = runner_pools.load_pools()["linux"]["members"]
        self.assertEqual(value["linux"], members[members.index(RUNG) + 1])


DEAD_SLOT = "glaeda-nightly-std-xcode-27.2"
LIVE_SLOT = "glaeda-nightly-std-xcode-26.6"


def slot_gates(as_of, rows):
    reading = gates(as_of, {RUNG: (0, 0)})
    reading["labels"] = {label: dict({"listening": 0, "busy": 0, "down": 0, "queued": 0, "oldest_queued_s": 0}, **row)
                         for label, row in rows.items()}
    return reading


class NightlySlot(unittest.TestCase):
    """CI_NIGHTLY_NEXT_BUILD_RUNNER leaves a nightly slot label with no live runner for a live one of its class."""

    NAME = "CI_NIGHTLY_NEXT_BUILD_RUNNER"
    # 2026-12-06: the 27.2 label's one runner was offline and 9 jobs had waited up to 22 h; 26.6 had 3 online.
    ROWS = {DEAD_SLOT: {"down": 1, "queued": 9, "oldest_queued_s": 22 * 3600},
            LIVE_SLOT: {"listening": 2, "busy": 1},
            "glaeda-nightly-xl-xcode-27.2": {"listening": 9},
            "glaeda-std-xcode-26.6": {"listening": 30},
            "mac-nightly": {"listening": 5}}

    def move(self, rows=None, *, current=DEAD_SLOT, as_of=NOW, owned=frozenset()):
        return runner_pools.nightly_slot_move({self.NAME: current}, slot_gates(as_of, rows or self.ROWS), now=NOW,
                                              owned=owned)

    def test_the_2026_12_06_slot_moves_to_the_live_label_of_its_class(self) -> None:
        name, target, was, why = self.move()
        self.assertEqual((name, target, was), (self.NAME, LIVE_SLOT, DEAD_SLOT))
        self.assertIn("9 jobs queued", why)
        # Only a nightly slot label of the same class: never the shared pool, another class, or a version-free name.
        self.assertIsNone(runner_label_policy.nightly_slot_reason(target))

    def test_it_stays_without_evidence(self) -> None:
        cases = {
            "a runner listening": dict(self.ROWS, **{DEAD_SLOT: {"listening": 1, "queued": 9, "oldest_queued_s": 9999}}),
            "a runner busy": dict(self.ROWS, **{DEAD_SLOT: {"busy": 1, "queued": 9, "oldest_queued_s": 9999}}),
            "nothing queued": dict(self.ROWS, **{DEAD_SLOT: {"down": 1}}),
            "a short wait": dict(self.ROWS, **{DEAD_SLOT: {"queued": 2, "oldest_queued_s": 29 * 60}}),
            "no row": {LIVE_SLOT: {"listening": 2}},
            "no live label of its class": dict(self.ROWS, **{LIVE_SLOT: {"down": 3}}),
        }
        for case, rows in cases.items():
            with self.subTest(case=case), contextlib.redirect_stdout(io.StringIO()):
                self.assertIsNone(self.move(rows))
        with self.subTest(case="a stale reading"):
            self.assertIsNone(self.move(as_of=NOW - runner_pools.FLEET_GATES_MAX_AGE - dt.timedelta(seconds=1)))
        with self.subTest(case="the overflow switch owns it"):
            self.assertIsNone(self.move(owned=frozenset({self.NAME})))
        for current in ("", "cmux-need-secret-nightly", "mac-nightly", "glaeda-std-xcode-27.2"):
            with self.subTest(current=current):
                rows = dict(self.ROWS, **{current: {"queued": 9, "oldest_queued_s": 9999}})
                self.assertIsNone(self.move(rows, current=current))

    def test_the_most_idle_then_the_newest_label_wins(self) -> None:
        rows = dict(self.ROWS, **{"glaeda-nightly-std-xcode-26.4": {"listening": 3}})
        self.assertEqual(self.move(rows)[1], "glaeda-nightly-std-xcode-26.4")
        rows = dict(self.ROWS, **{"glaeda-nightly-std-xcode-26.4": {"listening": 2, "busy": 1}})
        self.assertEqual(self.move(rows)[1], LIVE_SLOT)

    def test_main_writes_the_move(self) -> None:
        switch = Main.Switch({self.NAME: DEAD_SLOT,
                              runner_pools.FLEET_GATES_VARIABLE: json.dumps(slot_gates(NOW, self.ROWS))})
        with contextlib.redirect_stdout(io.StringIO()) as out:
            self.assertEqual(runner_pools.main([], {}, api=Main.Api(None), switch=switch, now=NOW), 0)
        self.assertIn((self.NAME, LIVE_SLOT), switch.writes)
        self.assertIn(f"{DEAD_SLOT} -> {LIVE_SLOT}", out.getvalue())
        # The next pass reads the live label and leaves it.
        again = Main.Switch(switch.variables)
        with contextlib.redirect_stdout(io.StringIO()):
            runner_pools.main([], {}, api=Main.Api(None), switch=again, now=NOW)
        self.assertNotIn(self.NAME, dict(again.writes))


def cut_gates(as_of, finished, cancelled, *, queued=(0, 0)):
    reading = gates(as_of, {RUNG: queued})
    reading["queues"][RUNG].update(finished=finished, cancelled_after_start=cancelled, window_s=3 * 3600)
    return reading


class CutShare(unittest.TestCase):
    """The rung is marked dead when the jobs it starts keep ending cancelled at their timeout, not only on a queue wait
    (2026-11-26/27: 720 of 2,943 fsr-* jobs, 24%, against 2.1% on the GCP pool)."""

    def test_threshold_and_sample_size(self) -> None:
        cases = (
            (2943, 720, True),    # 11-26 06Z..11-27 06Z on fsr-*
            (486, 51, False),     # fsr-* the 4 h after the 08:31Z mark: 10.5%
            (27379, 564, False),  # the GCP pool, same 4 h: 2.1%
            (100, 15, True),      # at the mark
            (100, 14, False),
            (runner_pools.CUT_MIN_FINISHED - 1, runner_pools.CUT_MIN_FINISHED - 1, False),  # too few to judge
            (runner_pools.CUT_MIN_FINISHED, runner_pools.CUT_MIN_FINISHED, True),
        )
        for finished, cancelled, dead in cases:
            with self.subTest(finished=finished, cancelled=cancelled):
                found = runner_pools.cut_share_dead(cut_gates(NOW, finished, cancelled), now=NOW)
                self.assertEqual(RUNG in found, dead)

    def test_only_a_fresh_well_formed_row_of_an_owned_lead_counts(self) -> None:
        stale = NOW - runner_pools.FLEET_GATES_MAX_AGE - dt.timedelta(seconds=1)
        self.assertEqual(runner_pools.cut_share_dead(cut_gates(stale, 400, 200), now=NOW), {})
        self.assertEqual(runner_pools.cut_share_dead(gates(NOW, {RUNG: (5, 30)}), now=NOW), {})  # an older publisher
        for bad in (None, {}, cut_gates(NOW, "many", 200), cut_gates(NOW, 100, 101)):
            with self.subTest(bad=bad):
                self.assertEqual(runner_pools.cut_share_dead(bad, now=NOW), {})
        blacksmith = cut_gates(NOW, 400, 200)
        blacksmith["queues"] = {"blacksmith-4vcpu-ubuntu-2404": blacksmith["queues"][RUNG]}
        self.assertEqual(runner_pools.cut_share_dead(blacksmith, now=NOW), {})

    def test_label_evidence_marks_the_rung_full_and_a_start_does_not_clear_it(self) -> None:
        snapshot = FleetGates.snapshot(FleetGates(), 0)
        snapshot["label_started"] = {RUNG: runner_pools.iso(NOW - dt.timedelta(minutes=1))}
        dead, started, notes = runner_pools.label_evidence(None, snapshot, now=NOW, gates=cut_gates(NOW, 400, 120))
        self.assertIn(RUNG, dead)
        self.assertNotIn(RUNG, started)
        self.assertTrue(any("ended cancelled" in note for note in notes))
        dead, _, _ = runner_pools.label_evidence(None, snapshot, now=NOW, gates=cut_gates(NOW, 400, 20))
        self.assertNotIn(RUNG, dead)

    def test_main_writes_the_dead_mark_and_moves_the_pools_off_the_rung(self) -> None:
        gcp = "cmux-fleet-linux-x64"
        snapshot = FleetGates.snapshot(FleetGates(), 0)
        # GCP full (its own snapshot wait), so the pools would ride the rung but for its cut share.
        snapshot["pools"][gcp] = {"queued": 40, "running": 600, "reserved_queued": 0, "oldest_queued_minutes": 30,
                                  "idle": 0}
        # A recent start on the rung: a per-job label takes a pool only with one (runner_pools.PER_JOB_PROOF).
        snapshot["label_started"] = {RUNG: runner_pools.iso(NOW - dt.timedelta(minutes=5))}
        healthy = Main.Switch({runner_pools.FLEET_GATES_VARIABLE: json.dumps(cut_gates(NOW, 400, 20))})
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner_pools.main([], {}, api=Main.Api(snapshot), switch=healthy, now=NOW), 0)
        self.assertEqual(json.loads(dict(healthy.writes)["RUNNER_POOLS"])["linux"], RUNG)
        cut = Main.Switch({runner_pools.FLEET_GATES_VARIABLE: json.dumps(cut_gates(NOW, 2943, 720))})
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner_pools.main([], {}, api=Main.Api(snapshot), switch=cut, now=NOW), 0)
        value = json.loads(dict(cut.writes)["RUNNER_POOLS"])
        self.assertEqual(value["_dead"].get(RUNG), runner_pools.iso(NOW))
        members = runner_pools.load_pools()["linux"]["members"]
        self.assertEqual(value["linux"], members[members.index(RUNG) + 1])


class FastWatch(unittest.TestCase):
    """Between the 10 min passes the watch re-judges the rung from CI_FLEET_GATES every 30 s."""

    def test_due_skips_a_rung_already_marked(self) -> None:
        reading = gates(NOW, {RUNG: (5, 200)})
        self.assertEqual(runner_pools.gates_due(reading, None, now=NOW), [RUNG])
        self.assertEqual(runner_pools.gates_due(reading, json.dumps({"_dead": {RUNG: runner_pools.iso(NOW)}}), now=NOW), [])
        self.assertEqual(runner_pools.gates_due(gates(NOW, {RUNG: (5, 60)}), None, now=NOW), [])
        self.assertEqual(runner_pools.gates_due(gates(NOW - dt.timedelta(minutes=9), {RUNG: (5, 900)}), None, now=NOW), [])

    def test_the_watch_ends_before_the_next_scheduled_run(self) -> None:
        start = dt.datetime(2026, 11, 27, 1, 3, 10, tzinfo=dt.timezone.utc)
        self.assertEqual(runner_pools.fast_watch_deadline(start), dt.datetime(2026, 11, 27, 1, 9, 40, tzinfo=dt.timezone.utc))
        early = dt.datetime(2026, 11, 27, 1, 0, 5, tzinfo=dt.timezone.utc)
        self.assertEqual(runner_pools.fast_watch_deadline(early), early + runner_pools.FAST_WATCH_MAX)

    def watch(self, readings, pools_raw="{}", *, minutes=5):
        """Run fast_watch() on a fake clock: readings[i] is CI_FLEET_GATES at tick i (the last one repeats)."""
        clock = [NOW]
        ticks = []
        passes = []

        class Switch:
            def get_variable(self, name):
                if name == runner_pools.FLEET_GATES_VARIABLE:
                    reading = readings[min(len(ticks) - 1, len(readings) - 1)]
                    return None if reading is None else json.dumps(reading(clock[0]))
                return pools_raw

        def sleep(seconds):
            clock[0] += dt.timedelta(seconds=seconds)
            ticks.append(clock[0])

        def run_pass(env, raw):
            passes.append(clock[0])
            return 0

        with contextlib.redirect_stdout(io.StringIO()):
            code = runner_pools.fast_watch({}, Switch(), clock=lambda: clock[0], sleep=sleep, run_pass=run_pass,
                                           deadline=NOW + dt.timedelta(minutes=minutes))
        self.assertEqual(code, 0)
        return ticks, passes

    def test_a_full_rung_gets_one_pass_within_a_tick(self) -> None:
        quiet = lambda now: gates(now, {RUNG: (1, 30)})  # noqa: E731
        full = lambda now: gates(now, {RUNG: (6, 130)})  # noqa: E731
        ticks, passes = self.watch([quiet, quiet, full])
        self.assertEqual(len(ticks), 10)
        self.assertEqual(passes, [NOW + dt.timedelta(seconds=90)])
        # Nothing due: no pass, and an unreadable reading is only skipped.
        self.assertEqual(self.watch([quiet, None])[1], [])
        # Marked already (the 10 min pass did it): no pass.
        self.assertEqual(self.watch([full], json.dumps({"_dead": {RUNG: runner_pools.iso(NOW)}}))[1], [])

    def test_no_switch_token_is_no_watch(self) -> None:
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner_pools.fast_watch({}, None, sleep=self.fail), 0)

    def test_the_watch_step_runs_on_schedule_after_the_pass_and_before_the_run_ends(self) -> None:
        workflow = yaml.safe_load((ROOT / ".github/workflows/ci-cloud-overflow-probe.yml").read_text())
        job = workflow["jobs"]["watch"]
        steps = job["steps"]
        [watch] = [s for s in steps if "--fast-watch" in str(s.get("run", ""))]
        [pools] = [s for s in steps if s.get("id") == "pools"]
        self.assertIn("github.event_name == 'schedule'", watch["if"])
        self.assertIn("steps.pools.outcome == 'success'", watch["if"])
        self.assertTrue(watch["continue-on-error"])
        self.assertLessEqual(watch["timeout-minutes"], 10)
        for name in ("SWITCH_TOKEN", "CI_FLEET_GATES", "GH_REPO"):
            self.assertEqual(watch["env"][name], pools["env"][name], name)
        self.assertEqual(pools["env"]["CI_FLEET_GATES"], "${{ vars.CI_FLEET_GATES }}")
        names = [s.get("name") for s in steps]
        self.assertLess(names.index(pools["name"]), names.index(watch["name"]))
        self.assertLess(names.index(watch["name"]), names.index("End this run's stuck probe"))
        # The watch's 9 min still fits the job's limit beside its probe and pass.
        self.assertGreaterEqual(job["timeout-minutes"], 30)


class SlowSpill(unittest.TestCase):
    """A Blacksmith macOS label that starts jobs, but slowly, spills its pool to the next member with headroom
    (runner_pools.slow_waits(), spill_target()). The loads are the janitor's 2026-11-28 snapshots."""
    M15, M26, M26L = "blacksmith-6vcpu-macos-15", "blacksmith-6vcpu-macos-26", "blacksmith-12vcpu-macos-26"
    POOLS = {"macos_15": {"why": "x", "members": [M15, M26]}, "macos_26": {"why": "x", "members": [M26]}}

    def snapshot(self, m15, m26, *, at=NOW - dt.timedelta(minutes=1), **extra):
        load = lambda q, o: {"queued": q, "running": 1, "reserved_queued": 0, "oldest_queued_minutes": o}
        return dict({"generated_at": runner_pools.iso(at), "truncated": False, "label_started": {},
                     "pools": {self.M15: load(*m15), self.M26: load(*m26), self.M26L: load(4, 15)}}, **extra)

    def step(self, current, snapshot, now=NOW):
        waits = runner_pools.slow_waits(snapshot, now=now)
        return runner_pools.reconcile(current, self.POOLS, dead_now=(), served_now=(), now=now, waits=waits)

    def test_a_slow_label_spills_to_a_next_member_with_headroom(self) -> None:
        # 11-28T14:51Z: macOS 15 8 queued, oldest 118 min; macOS 26 2 queued, oldest 0.
        value, lines = self.step({}, self.snapshot((8, 118), (2, 0)))
        self.assertEqual(value["macos_15"], self.M26)
        self.assertEqual(value["macos_26"], self.M26)
        self.assertEqual(value[runner_pools.SLOW_KEY], {self.M15: runner_pools.iso(NOW)})
        self.assertTrue(any("spilling to" in line for line in lines), lines)

    def test_no_spill_onto_a_busy_next_member(self) -> None:
        # 11-28T14:23Z: macOS 15 oldest 100 min, but macOS 26 oldest 28: moving there starves its 12 vCPU sibling.
        value, lines = self.step({}, self.snapshot((11, 100), (19, 28)))
        self.assertEqual(value["macos_15"], self.M15)
        self.assertIn(self.M15, value[runner_pools.SLOW_KEY])
        self.assertTrue(any("no headroom" in line for line in lines), lines)
        # Under half the bound starts a spill; between half and all of it only keeps one.
        half = runner_pools.SLOW_SPILL_MINUTES / 2
        value, _ = self.step({}, self.snapshot((11, 100), (3, half)))
        self.assertEqual(value["macos_15"], self.M15)
        spilled, _ = self.step({}, self.snapshot((11, 100), (3, 0)))
        kept, _ = self.step(spilled, self.snapshot((11, 100), (3, half)))
        self.assertEqual(kept["macos_15"], self.M26)
        back, _ = self.step(spilled, self.snapshot((11, 100), (3, runner_pools.SLOW_SPILL_MINUTES)))
        self.assertEqual(back["macos_15"], self.M15)

    def test_a_wait_under_the_bound_or_nothing_queued_is_not_slow(self) -> None:
        for m15 in ((3, runner_pools.SLOW_SPILL_MINUTES - 1), (0, 154)):
            value, _ = self.step({}, self.snapshot(m15, (2, 0)))
            self.assertEqual(value["macos_15"], self.M15, m15)
            self.assertNotIn(runner_pools.SLOW_KEY, value)

    def test_the_pool_moves_back_when_the_queue_clears(self) -> None:
        spilled, _ = self.step({}, self.snapshot((8, 118), (2, 0)))
        # Still past half the bound: the mark holds, so a queue draining by one start does not flap the pool.
        held, _ = self.step(spilled, self.snapshot((4, runner_pools.SLOW_SPILL_MINUTES / 2), (2, 0)))
        self.assertEqual(held["macos_15"], self.M26)
        # 11-28T16:15Z: macOS 15 drained (0 queued).
        back, lines = self.step(held, self.snapshot((0, 0), (16, 27)))
        self.assertEqual(back["macos_15"], self.M15)
        self.assertNotIn(self.M15, back[runner_pools.SLOW_KEY])
        self.assertTrue(any("queue cleared" in line for line in lines), lines)

    def test_no_fresh_complete_snapshot_keeps_the_state(self) -> None:
        spilled, _ = self.step({}, self.snapshot((8, 118), (2, 0)))
        stale = self.snapshot((0, 0), (2, 0), at=NOW - runner_pools.SNAPSHOT_MAX_AGE - dt.timedelta(minutes=5))
        truncated = self.snapshot((0, 0), (2, 0), truncated=True, listed=10, total=400)
        for snapshot in (None, stale, truncated, {"generated_at": "nope"}):
            self.assertIsNone(runner_pools.slow_waits(snapshot, now=NOW))
            kept, lines = self.step(spilled, snapshot)
            self.assertEqual(kept["macos_15"], self.M26, snapshot)
            self.assertEqual(kept[runner_pools.SLOW_KEY], spilled[runner_pools.SLOW_KEY])
            self.assertTrue(any("slow marks kept" in line for line in lines), lines)
            # A pool not yet spilled never spills on missing data.
            unspilled = dict(spilled, macos_15=self.M15)
            self.assertEqual(self.step(unspilled, snapshot)[0]["macos_15"], self.M15)

    def test_the_mark_round_trips_and_a_bad_one_is_dropped(self) -> None:
        spilled, _ = self.step({}, self.snapshot((8, 118), (2, 0)))
        parsed, dropped = runner_pools.parse_value(runner_pools.render(spilled), self.POOLS)
        self.assertEqual(parsed[runner_pools.SLOW_KEY], spilled[runner_pools.SLOW_KEY])
        self.assertEqual(dropped, [])
        bad = dict(spilled, **{runner_pools.SLOW_KEY: {"cmux-linux": runner_pools.iso(NOW),
                                                        self.M15: "x"}})
        parsed, dropped = runner_pools.parse_value(json.dumps(bad), self.POOLS)
        self.assertNotIn(runner_pools.SLOW_KEY, parsed)
        self.assertEqual(len(dropped), 1)

    def test_the_declared_macos_15_pool_spills_to_macos_26_and_swift_package_tests_stays_on_15(self) -> None:
        pools = runner_pools.load_pools()
        self.assertEqual(pools["macos_15"]["members"][:2], [self.M15, self.M26])
        value, _ = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW,
                                          waits=runner_pools.slow_waits(self.snapshot((8, 118), (2, 0)), now=NOW))
        self.assertEqual(value["macos_15"], self.M26)
        # Zig 0.15.2 cannot link the Ghostty helper on macOS 26, so swift-package-tests names the label, not the pool.
        job = yaml.safe_load((ROOT / ".github/workflows/ci-macos.yml").read_text())["jobs"]["swift-package-tests"]
        self.assertNotIn("RUNNER_POOLS", job["runs-on"])
        self.assertTrue(job["runs-on"].endswith("|| 'blacksmith-6vcpu-macos-15') }}"), job["runs-on"])

    def test_main_spills_and_a_failed_snapshot_read_keeps_the_spill(self) -> None:
        class Refused:
            def snapshot(self, *, now):
                raise RuntimeError("HTTP 403: API rate limit exceeded")
        switch = Main.Switch()
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(runner_pools.main([], {}, api=Main.Api(self.snapshot((8, 118), (2, 0))),
                                               switch=switch, now=NOW), 0)
        raw = dict(switch.writes)["RUNNER_POOLS"]
        self.assertEqual(json.loads(raw)["macos_15"], self.M26)
        again = Main.Switch()
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.assertEqual(runner_pools.main([], {"RUNNER_POOLS": raw}, api=Refused(), switch=again, now=NOW), 0)
        self.assertNotIn("RUNNER_POOLS", dict(again.writes))
        self.assertIn("slow marks kept", out.getvalue())


class LinuxSlowSpill(unittest.TestCase):
    """A Blacksmith Linux size that keeps starting jobs but backs up spills to Namespace, never to another Blacksmith
    size (they share the org's vCPU cap). The loads are 2026-12-14 23:08Z's: 16 vCPU 33 queued, oldest 28 min."""
    B16, B8, B32 = "blacksmith-16vcpu-ubuntu-2404", "blacksmith-8vcpu-ubuntu-2404", "blacksmith-32vcpu-ubuntu-2404"
    N16 = "nscloud-ubuntu-24.04-amd64-16x64"
    POOLS = {"linux_16": {"why": "x", "members": [B16, B8, B32, N16]},
             "linux_8": {"why": "x", "members": [B8, B16]}}

    def snapshot(self, b16, *, b8=(2, 1), at=NOW - dt.timedelta(minutes=1)):
        load = lambda q, o: {"queued": q, "running": 3, "reserved_queued": 0, "oldest_queued_minutes": o}
        return {"generated_at": runner_pools.iso(at), "truncated": False, "label_started": {},
                "pools": {self.B16: load(*b16), self.B8: load(*b8), self.B32: load(6, 30)}}

    def step(self, current, snapshot, now=NOW):
        waits = runner_pools.slow_waits(snapshot, now=now)
        return runner_pools.reconcile(current, self.POOLS, dead_now=(), served_now=(), now=now, waits=waits)

    def test_a_backed_up_linux_size_spills_to_namespace_not_to_another_blacksmith_size(self) -> None:
        value, lines = self.step({}, self.snapshot((33, 28)))
        self.assertEqual(value["linux_16"], self.N16)
        self.assertIn(self.B16, value[runner_pools.SLOW_KEY])
        self.assertTrue(any("spilling to " + self.N16 in line for line in lines), lines)

    def test_with_no_namespace_member_the_pool_stays(self) -> None:
        value, _ = self.step({}, self.snapshot((2, 1), b8=(20, 40)))
        self.assertEqual(value["linux_8"], self.B8)

    def test_the_pool_comes_back_once_the_queue_clears(self) -> None:
        spilled, _ = self.step({}, self.snapshot((33, 28)))
        back, lines = self.step(spilled, self.snapshot((1, 1)))
        self.assertEqual(back["linux_16"], self.B16)
        self.assertTrue(any("takes its pools back" in line for line in lines), lines)

    def test_linux_spills_past_tighter_three_minute_cutoff(self) -> None:
        self.assertEqual(runner_pools.SLOW_SPILL_LINUX_MINUTES, 3.0)
        value, lines = self.step({}, self.snapshot((5, 4)))
        self.assertEqual(value["linux_16"], self.N16)
        self.assertIn(self.B16, value[runner_pools.SLOW_KEY])
        self.assertTrue(any("spilling to " + self.N16 in line for line in lines), lines)

    def test_namespace_led_pool_spills_symmetrically_to_blacksmith(self) -> None:
        n8, b8 = "nscloud-ubuntu-24.04-amd64-8x32", self.B8
        pools = {"cmux-need-8c": {"why": "x", "members": [n8, b8]}}
        self.assertEqual(runner_pools.spec_problems(pools), [])
        self.assertTrue(runner_pools.spec_problems({"only_ns": {"why": "x", "members": [n8]}}))
        snap = {"generated_at": runner_pools.iso(NOW - dt.timedelta(minutes=1)), "truncated": False, "label_started": {},
                "pools": {n8: {"queued": 4, "running": 2, "reserved_queued": 0, "oldest_queued_minutes": 4},
                          b8: {"queued": 0, "running": 2, "reserved_queued": 0, "oldest_queued_minutes": 0}}}
        waits = runner_pools.slow_waits(snap, now=NOW)
        spilled, lines = runner_pools.reconcile({}, pools, dead_now=(), served_now=(), now=NOW, waits=waits)
        self.assertEqual(spilled["cmux-need-8c"], b8)
        self.assertIn(n8, spilled[runner_pools.SLOW_KEY])
        self.assertTrue(any("spilling to " + b8 in line for line in lines), lines)


class SlowSpillReplay(unittest.TestCase):
    """The data behind SLOW_SPILL_MINUTES (cmux#65148): 29 janitor snapshots, 2026-11-27 18:17Z to 11-28 16:15Z,
    replayed through reconcile() by scripts/ci/macos_pool_replay.py. A change to the slow rule that moves these
    numbers must restate them here and in the rule's comment."""

    def setUp(self) -> None:
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import macos_pool_replay
        self.replay = macos_pool_replay
        self.data = macos_pool_replay.load()

    def test_the_fixture_holds_no_runner_names_or_other_labels(self) -> None:
        self.assertEqual(len(self.data["snapshots"]), 29)
        for snapshot in self.data["snapshots"]:
            self.assertNotIn("running", snapshot)
            for label in snapshot["pools"]:
                self.assertRegex(label, runner_pools.SLOW_SPILL)

    def test_the_fixture_pool_is_the_declared_macos_15_pool(self) -> None:
        declared = runner_pools.members(runner_pools.load_pools()["macos_15"])
        self.assertEqual(self.data["pools"]["macos_15"]["members"], declared)

    def test_the_bound_brings_the_median_swift_check_wait_under_10_min(self) -> None:
        result = self.replay.replay(self.data["snapshots"], self.data["pools"], runner_pools.SLOW_SPILL_MINUTES)
        self.assertEqual(runner_pools.SLOW_SPILL_MINUTES, 20.0)
        self.assertEqual((result["spilled"], result["median_before"], result["median_after"]), (11, 21.0, 3.0))
        self.assertLess(result["median_after"], 10)
        self.assertEqual((round(result["mean_before"]), round(result["mean_after"])), (38, 15))

    def test_a_spill_lands_only_on_macos_26_under_10_min(self) -> None:
        result = self.replay.replay(self.data["snapshots"], self.data["pools"], 20.0)
        previous = None
        for row in result["rows"]:
            if row["chosen"] == self.replay.OTHER and previous != self.replay.OTHER:
                self.assertLess(row["other"], 10, row)
            previous = row["chosen"]

    def test_the_replay_leaves_the_module_bound_unchanged(self) -> None:
        self.replay.replay(self.data["snapshots"], self.data["pools"], 30.0)
        self.assertEqual(runner_pools.SLOW_SPILL_MINUTES, 20.0)



class NeedClassMembers(unittest.TestCase):
    """RFD 0185 section 5.3: a pool member may be a label array (a need class's words); single labels read as
    before. Leo, 2026-12-06: "Stop having the Glaeda labels; we're retiring them in favour of better easier ones"."""

    def pools(self, members):
        with tempfile.TemporaryDirectory() as d:
            path = Path(d) / "runners.json"
            path.write_text(json.dumps({"pools": {"mac_s": {"why": "t", "members": members}}}))
            return runner_pools.load_pools(path)

    def test_an_array_member_round_trips(self):
        pools = self.pools([["cmux-mac", "cmux-s"], "mac-std"])
        current, dropped = runner_pools.parse_value(json.dumps({"mac_s": ["cmux-mac", "cmux-s"]}), pools)
        self.assertEqual((current["mac_s"], dropped), ("cmux-mac+cmux-s", []))
        self.assertEqual(json.loads(runner_pools.render(current))["mac_s"], ["cmux-mac", "cmux-s"])
        self.assertEqual(runner_pools.value_problems(current, pools), [])
        current, _ = runner_pools.parse_value(json.dumps({"mac_s": "mac-std"}), pools)
        self.assertEqual(json.loads(runner_pools.render(current))["mac_s"], "mac-std")

    def test_an_array_outside_the_members_or_a_bad_member_is_refused(self):
        pools = self.pools([["cmux-mac", "cmux-s"], "mac-std"])
        current, dropped = runner_pools.parse_value(json.dumps({"mac_s": ["cmux-mac", "cmux-m"]}), pools)
        self.assertNotIn("mac_s", current)
        self.assertTrue(dropped)
        for bad in ([], ["a+b"], ["x", "x"], ["cmux-mac", 1]):
            with self.subTest(member=bad), self.assertRaises(ValueError):
                self.pools([bad, "mac-std"])


if __name__ == "__main__":
    unittest.main()
