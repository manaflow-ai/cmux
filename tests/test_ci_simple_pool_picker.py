#!/usr/bin/env python3
"""Behavior tests for the live per-label macOS pool rule."""

from __future__ import annotations

import contextlib
import dataclasses
import datetime as dt
import importlib.util
import io
import json
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path: one module object per file, so a test that patches it
# patches what every other test reads (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import simple_pool_picker as picker  # noqa: E402


def pool(label: str, capacity: int, running: int = 0, queued: int = 0, *, reserved: int = 0,
         free: int | None = None, xcode_app: str = ""):
    return picker.Pool(label, capacity, running, queued, free=free, reserved=reserved, xcode_app=xcode_app)


class PickRuleTests(unittest.TestCase):
    def test_declared_priority_bands_and_queued_only_preemption(self):
        self.assertEqual(picker.PRIORITY_BANDS,
                         (picker.PRIORITY_NIGHTLY, picker.PRIORITY_PROMOTE, picker.PRIORITY_PR,
                          picker.PRIORITY_DEV, picker.PRIORITY_SIDE_JOB))
        self.assertEqual(picker.priority_quota(picker.PRIORITY_NIGHTLY, 14), 14)
        self.assertEqual(picker.priority_quota(picker.PRIORITY_PR, 14), 14)
        self.assertEqual(picker.priority_quota(picker.PRIORITY_DEV, 14), 4)
        self.assertEqual(picker.preemptible_queued({picker.PRIORITY_SIDE_JOB: 2}, picker.PRIORITY_NIGHTLY),
                         (picker.PRIORITY_SIDE_JOB,))
        self.assertEqual(picker.preemptible_queued({picker.PRIORITY_SIDE_JOB: 2}, picker.PRIORITY_SIDE_JOB), ())

    def test_pick_reports_lower_queued_bands_without_preempting_running_jobs(self):
        state = picker.State(
            jobs=1,
            band=picker.PRIORITY_NIGHTLY,
            blacksmith=(pool(picker.BLACKSMITH[1], 10, running=9, queued=1),),
        )
        # No running count is included in the preemption metadata. The caller
        # may reconcile only queued work represented by queued_bands.
        state = dataclasses.replace(state, blacksmith=(dataclasses.replace(
            state.blacksmith[0], queued_bands={picker.PRIORITY_SIDE_JOB: 3}),))
        choice = picker.pick(state)
        self.assertEqual(choice.preempted, (picker.PRIORITY_SIDE_JOB,))

    def test_table_driven_rule(self):
        cases = [
            (
                "2026-09-30 12vcpu full with 100 queued, 6vcpu-26 idle",
                picker.State(
                    jobs=1,
                    blacksmith=(pool(picker.BLACKSMITH[0], 5, 5, 100), pool(picker.BLACKSMITH[1], 10), pool(picker.BLACKSMITH[2], 10)),
                ),
                picker.BLACKSMITH[1],
            ),
            (
                "owned free slots win",
                picker.State(jobs=2, owned=(pool("glaeda-std-xcode-26.6", 8, free=2),),
                             blacksmith=(pool(picker.BLACKSMITH[0], 5),), owned_enabled=True),
                "glaeda-std-xcode-26.6",
            ),
            (
                "forks use an ephemeral Blacksmith pool",
                picker.State(jobs=1, fork=True, owned=(pool("glaeda-std-xcode-26.6", 8, free=8),),
                             blacksmith=(pool(picker.BLACKSMITH[0], 5),), owned_enabled=True),
                picker.BLACKSMITH[0],
            ),
            (
                "queued release work holds its whole label",
                picker.State(jobs=1, blacksmith=(pool(picker.BLACKSMITH[0], 5, reserved=1),
                                                 pool(picker.BLACKSMITH[1], 10))),
                picker.BLACKSMITH[1],
            ),
            (
                "all full uses the lowest queued plus running ratio",
                picker.State(jobs=1, blacksmith=(pool(picker.BLACKSMITH[0], 5, 5, 1),
                                                 pool(picker.BLACKSMITH[1], 10, 10, 0),
                                                 pool(picker.BLACKSMITH[2], 10, 10, 5))),
                picker.BLACKSMITH[1],
            ),
        ]
        for name, state, expected in cases:
            with self.subTest(name=name):
                self.assertEqual(picker.pick(state).label, expected)

    def test_ties_follow_blacksmith_order(self):
        state = picker.State(jobs=1, blacksmith=tuple(pool(label, picker.BLACKSMITH_CAPACITY[label],
                                                         picker.BLACKSMITH_CAPACITY[label]) for label in picker.BLACKSMITH))
        self.assertEqual(picker.pick(state).label, picker.BLACKSMITH[0])

    def test_owned_capacity_uses_free_not_queue(self):
        state = picker.State(jobs=3, owned=(pool("glaeda-std-xcode-26.6", 8, running=5, queued=20),),
                             blacksmith=(pool(picker.BLACKSMITH[0], 5),), owned_enabled=True)
        self.assertEqual(picker.pick(state).label, "glaeda-std-xcode-26.6")

    def test_gui_required_skips_aws_owned_pool(self):
        state = picker.State(
            jobs=1,
            owned=(pool("glaeda-aws-std-xcode-26.6", 5, free=5),),
            blacksmith=(pool(picker.BLACKSMITH[1], 10),),
            owned_enabled=True,
            gui_required=True,
        )
        choice = picker.pick(state)
        self.assertEqual(choice.label, picker.BLACKSMITH[1])
        self.assertFalse(choice.owned)

    def test_gui_required_prefers_a_gui_capable_mini_over_aws(self):
        state = picker.State(
            jobs=1,
            owned=(
                pool("glaeda-aws-std-xcode-26.6", 5, free=5),
                pool("glaeda-std-xcode-26.6", 5, free=5),
            ),
            blacksmith=(pool(picker.BLACKSMITH[1], 10),),
            owned_enabled=True,
            gui_required=True,
        )
        self.assertEqual(picker.pick(state).label, "glaeda-std-xcode-26.6")

    def test_owned_retry_uses_matching_blacksmith_xcode(self):
        state = picker.State(
            jobs=1,
            owned=(pool("glaeda-aws-std-xcode-26.3", 5, free=5,
                        xcode_app="/Applications/Xcode_26.3.app"),),
            blacksmith=(
                pool(picker.BLACKSMITH[0], 5, xcode_app="/Applications/Xcode_26.6.app"),
                pool(picker.BLACKSMITH[2], 10, xcode_app="/Applications/Xcode_26.3.app"),
            ),
            owned_enabled=True,
        )
        choice = picker.pick(state)
        self.assertEqual(choice.label, "glaeda-aws-std-xcode-26.3")
        self.assertEqual(choice.retry_label, picker.BLACKSMITH[2])


LIGHT = "glaeda-light-xcode-26.6"
STD = "glaeda-std-xcode-26.6"
OWNED_ENV = {
    "GITHUB_REPOSITORY": "manaflow-ai/cmux",
    "CI_PR_POOL_OWNED": "1",
    "CI_OWNED_POOL_SLOTS": json.dumps({STD: 42, LIGHT: 4, "glaeda-root-light-xcode-26.6": 2}),
    "CMUX_CI_XCODE_APP_PR": "/Applications/Xcode_26.6.app",
    "RUN_MACOS": "true",
}


def runner(name, labels, *, busy, status="online"):
    return {"name": name, "status": status, "busy": busy, "labels": [{"name": label} for label in labels]}


def light_runner(index, *, busy, status="online"):
    return runner(f"light-{index}", [LIGHT, "glaeda-root-light-xcode-26.6", "glaeda-side-light-xcode-26.6"],
                  busy=busy, status=status)


def std_runner(index, *, busy):
    return runner(f"std-{index}", [STD, "glaeda-root-std-xcode-26.6", "glaeda-gui-std-xcode-26.6"], busy=busy)


def snapshot(pools):
    return {"version": 1, "generated_at": "2026-10-01T04:15:00Z", "pools": pools}


def observed(runners, pools, *, jobs=4, env=None, runners_error=None):
    """observe() over a fake live read: these runners, this janitor snapshot."""
    class Fake(picker.LiveState):
        def runners(self):
            if runners_error:
                raise runners_error
            return runners

        def snapshot(self):
            return snapshot(pools)

        def active_jobs(self):
            # GitHub has no repository-wide job listing (HTTP 404).
            raise OSError("HTTP Error 404: Not Found")

    original = picker.LiveState
    picker.LiveState = Fake
    try:
        return picker.observe(token="t", repository="manaflow-ai/cmux", jobs=jobs,
                              env=env or OWNED_ENV, fork=False)
    finally:
        picker.LiveState = original


class ConfiguredPoolTests(unittest.TestCase):
    """Only the pools CI_OWNED_POOL_SLOTS lists are owned pools."""

    def test_an_unlisted_owned_looking_label_is_never_picked(self):
        # Ten idle aws runners carry glaeda-std-xcode-26.3, which sorts before
        # the minis' 26.6; picking it sent compile admission to five runners
        # per EC2 Mac while the minis sat idle (cmux#17207).
        aws = [runner(f"aws-{index}", ["glaeda-std-xcode-26.3", "glaeda-root-std-xcode-26.3"], busy=False)
               for index in range(10)]
        minis = [std_runner(index, busy=False) for index in range(8)]
        choice = picker.pick(observed(aws + minis, {}))
        self.assertEqual(choice.label, STD)
        busy_minis = [std_runner(index, busy=True) for index in range(8)]
        self.assertNotEqual(picker.pick(observed(aws + busy_minis, {})).label, "glaeda-std-xcode-26.3")


class BlacksmithStallTests(unittest.TestCase):
    """One stall rule (blacksmith_stalled): a label whose oldest job has waited BLACKSMITH_STALL_MINUTES
    with nothing starting has no free slot, whatever its running count says."""

    @staticmethod
    def state(pools, *, age=0.0, jobs=1):
        with mock.patch.object(picker, "snapshot_age", return_value=age):
            return picker.state_from(jobs=jobs, env={}, fork=False, runners=None,
                                     snapshot={"generated_at": "2026-10-27T06:13:01Z", "pools": pools},
                                     fallback=picker.BLACKSMITH[1], owned_enabled=False)

    def test_a_stalled_macos_26_label_beside_a_free_macos_15_slot_picks_macos_15(self):
        """2026-10-27 06:13Z: 12 vCPU macOS 26 had 44 queued (oldest 396 min) and 0 running, so it
        read as 5 free slots and took nightly 40452273751's verify jobs."""
        state = self.state({picker.BLACKSMITH[0]: {"queued": 3, "running": 0, "oldest_queued_minutes": 50},
                            picker.BLACKSMITH[1]: {"queued": 3, "running": 0, "oldest_queued_minutes": 50},
                            picker.BLACKSMITH[2]: {"queued": 0, "running": 1}})
        by_label = {item.label: item for item in state.blacksmith}
        self.assertTrue(by_label[picker.BLACKSMITH[0]].stalled)
        self.assertEqual(by_label[picker.BLACKSMITH[0]].available, 0)
        self.assertFalse(by_label[picker.BLACKSMITH[2]].stalled)
        self.assertEqual(picker.pick(state).label, picker.BLACKSMITH[2])

    def test_the_threshold_is_the_named_constant_and_counts_the_snapshot_age(self):
        limit = picker.BLACKSMITH_STALL_MINUTES
        self.assertEqual(limit, 10)
        self.assertFalse(picker.blacksmith_stalled(2, limit - 1))
        self.assertTrue(picker.blacksmith_stalled(2, limit))
        self.assertTrue(picker.blacksmith_stalled(2, limit - 4, age=4))
        self.assertFalse(picker.blacksmith_stalled(0, 500))
        small = picker.BLACKSMITH[1]
        young = self.state({small: {"queued": 2, "running": 0, "oldest_queued_minutes": limit - 1}})
        self.assertFalse({item.label: item for item in young.blacksmith}[small].stalled)
        aged = self.state({small: {"queued": 2, "running": 0, "oldest_queued_minutes": limit - 1}}, age=2)
        self.assertTrue({item.label: item for item in aged.blacksmith}[small].stalled)

    def test_a_12vcpu_label_with_any_queued_job_is_routed_around_not_disabled(self):
        """2026-11-29: compile admission 141274494514 waited 19.6 min on the single 12vcpu host (a 6vcpu job of the
        run started in 49 s). With queued jobs and young ones, capacity - running still read free slots, so the run
        (or its borrowed compile) took it. Now a queued job on it is no room; an empty one still is."""
        large, small = picker.BLACKSMITH[0], picker.BLACKSMITH[1]
        busy = self.state({large: {"queued": 4, "running": 1, "oldest_queued_minutes": 2},
                           small: {"queued": 0, "running": 2}}, jobs=4)
        by_label = {item.label: item for item in busy.blacksmith}
        self.assertTrue(by_label[large].stalled)
        choice = picker.pick(busy)
        self.assertEqual((choice.label, choice.admission_label), (small, ""))
        idle = self.state({large: {"queued": 0, "running": 1}, small: {"queued": 0, "running": 2}}, jobs=4)
        self.assertEqual(picker.pick(idle).label, large)
        only = self.state({large: {"queued": 4, "running": 1, "oldest_queued_minutes": 2},
                           small: {"queued": 9, "running": 10, "oldest_queued_minutes": 2},
                           picker.BLACKSMITH[2]: {"queued": 9, "running": 10, "oldest_queued_minutes": 2}})
        self.assertIn(picker.pick(only).label, picker.BLACKSMITH, "a full snapshot still picks a label")

    def test_a_dead_macos_26_label_with_its_queue_cleared_has_no_free_slot(self):
        """2026-10-30: blacksmith-12vcpu-macos-26 ran nothing and started no job for about a day; with its queue
        cleared the stall rule alone read its five slots free (blacksmith_dead())."""
        large, small = picker.BLACKSMITH[0], picker.BLACKSMITH[1]
        generated = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=2)
        stamp = (generated - dt.timedelta(minutes=1)).strftime("%Y-%m-%dT%H:%M:%SZ")
        pools = {large: {"queued": 0, "running": 0}, small: {"queued": 0, "running": 5}}
        snap = {"generated_at": generated.strftime("%Y-%m-%dT%H:%M:%SZ"), "pools": pools,
                "label_started": {small: stamp}}
        state = picker.state_from(jobs=1, env={}, fork=False, runners=None, snapshot=snap,
                                  fallback=small, owned_enabled=False)
        by_label = {item.label: item for item in state.blacksmith}
        self.assertTrue(by_label[large].stalled)
        self.assertNotEqual(picker.pick(state).label, large)
        # Without start evidence (an older janitor) the label reads as before.
        del snap["label_started"]
        state = picker.state_from(jobs=1, env={}, fork=False, runners=None, snapshot=snap,
                                  fallback=small, owned_enabled=False)
        self.assertFalse({item.label: item for item in state.blacksmith}[large].stalled)

    def test_both_macos_26_labels_dead_with_jobs_left_waiting_have_no_free_slot(self):
        """Every label showing nothing used to read as none dead. A job left waiting proves a label is not idle."""
        large, small = picker.BLACKSMITH[0], picker.BLACKSMITH[1]
        generated = dt.datetime.now(dt.timezone.utc) - dt.timedelta(minutes=2)
        snap = {"generated_at": generated.strftime("%Y-%m-%dT%H:%M:%SZ"), "label_started": {},
                "pools": {large: {"queued": 0, "running": 0}, small: {"queued": 0, "running": 0}}}
        self.assertEqual(picker.dead_macos_26(snap), set())  # a quiet hour: both may just be idle
        snap["pools"] = {large: {"queued": 4, "running": 0, "oldest_queued_minutes": 90},
                         small: {"queued": 2, "running": 0, "oldest_queued_minutes": 75}}
        self.assertEqual(picker.dead_macos_26(snap), {large, small})
        state = picker.state_from(jobs=1, env={}, fork=False, runners=None, snapshot=snap,
                                  fallback=small, owned_enabled=False)
        self.assertTrue(all(item.stalled for item in state.blacksmith if item.label in (large, small)))

    def test_with_every_label_full_a_moving_one_beats_a_stalled_one(self):
        state = picker.State(jobs=1, blacksmith=(
            dataclasses.replace(pool(picker.BLACKSMITH[0], 5, 0, 1), stalled=True),
            pool(picker.BLACKSMITH[1], 10, 10, 30),
            dataclasses.replace(pool(picker.BLACKSMITH[2], 10, 0, 1), stalled=True)))
        self.assertEqual(picker.pick(state).label, picker.BLACKSMITH[1])
        every = picker.State(jobs=1, blacksmith=tuple(
            dataclasses.replace(item, stalled=True) for item in state.blacksmith))
        self.assertTrue(picker.pick(every).label.startswith("blacksmith-"))


class LiveRunnerReadTests(unittest.TestCase):
    """The organization has hundreds of runners; the minis are not on the first page."""

    def test_runners_reads_every_page(self):
        pages = {
            1: [runner(f"other-{index}", ["blacksmith-6vcpu-macos-26"], busy=False) for index in range(100)],
            2: [std_runner(index, busy=False) for index in range(30)],
        }
        asked = []

        class Paged(picker.LiveState):
            def _group_runners(self):
                raise RuntimeError("group unread")

            def _get(self, path):
                asked.append(path)
                page = int(path.rsplit("page=", 1)[1]) if "&page=" in path else 1
                return {"total_count": 130, "runners": pages.get(page, [])}

        runners = Paged("t", "manaflow-ai/cmux").runners()
        self.assertEqual(len(runners), 130)
        self.assertEqual(len(asked), 2)

    def test_unconfigured_aws_family_is_not_discovered(self):
        aws = [runner(f"aws-{index}", [
            "glaeda-aws-std-xcode-26.3",
            "glaeda-aws-root-std-xcode-26.3",
        ], busy=False) for index in range(10)]
        minis = [std_runner(index, busy=False) for index in range(8)]
        choice = picker.pick(observed(aws + minis, {}))
        self.assertEqual(choice.label, STD)

    def test_configured_aws_family_can_be_selected(self):
        aws_label = "glaeda-aws-std-xcode-26.3"
        env = {**OWNED_ENV, "CMUX_CI_XCODE_APP_PR": "/Applications/Xcode_26.3.app",
               "CI_OWNED_POOL_SLOTS": json.dumps({aws_label: 10})}
        aws = [runner(f"aws-{index}", [aws_label], busy=False) for index in range(10)]
        choice = picker.pick(observed(aws, {}, env=env))
        self.assertEqual(choice.label, aws_label)
        self.assertEqual(choice.xcode_app, "/Applications/Xcode_26.3.app")

    def test_aws_family_queue_does_not_charge_the_mini_family(self):
        aws_label = "glaeda-aws-std-xcode-26.6"
        env = {**OWNED_ENV,
               "CI_OWNED_POOL_SLOTS": json.dumps({STD: 8, aws_label: 8})}
        runners = [std_runner(index, busy=False) for index in range(8)]
        runners += [runner(f"aws-{index}", [aws_label], busy=False) for index in range(8)]
        state = observed(runners, {aws_label: {"queued": 8}}, env=env, jobs=1)
        by_label = {pool.label: pool for pool in state.owned}
        self.assertEqual(by_label[STD].available, 8)
        self.assertEqual(by_label[aws_label].available, 0)

    def test_owned_order_uses_numeric_versions_and_namespace_tie_break(self):
        labels = [
            "glaeda-aws-std-xcode-26.10",
            "glaeda-std-xcode-26.6",
            "glaeda-aws-std-xcode-26.6",
            "glaeda-std-xcode-26.10",
        ]
        self.assertEqual(sorted(labels, key=picker.owned_order), [
            "glaeda-std-xcode-26.6",
            "glaeda-aws-std-xcode-26.6",
            "glaeda-std-xcode-26.10",
            "glaeda-aws-std-xcode-26.10",
        ])


class OwnedQueueTests(unittest.TestCase):
    """An owned pool's free runners are its idle runners less the jobs queued on its family."""

    def test_stale_xcode_pool_labels_are_not_eligible(self):
        stale = runner("stale", ["glaeda-std-xcode-26.3"], busy=False)
        current = std_runner(0, busy=False)
        state = observed([stale, current], {}, jobs=1)
        self.assertNotIn("glaeda-std-xcode-26.3", {pool.label for pool in state.owned})
        self.assertEqual(picker.pick(state).label, STD)

    def test_a_pin_no_slot_names_never_routes_on_the_slots_xcode(self):
        # 2026-11-28 23:18Z on: CMUX_CI_XCODE_APP_PR moved to 27.2 while every slot and runner
        # label stayed 26.6, so no owned pool was eligible and every PR went to Blacksmith.
        env = {**OWNED_ENV, "CMUX_CI_XCODE_APP_PR": "/Applications/Xcode_27.2.app"}
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr):
            state = observed([std_runner(0, busy=False)], {}, jobs=1, env=env)
        choice = picker.pick(state)
        self.assertFalse(choice.owned)
        self.assertTrue(choice.label.startswith("blacksmith-"), choice)
        self.assertIn("::warning title=CMUX_CI_XCODE_APP_PR::", stderr.getvalue())
        routed, warning = picker.routable_xcode_app("/Applications/Xcode_27.2.app", OWNED_ENV["CI_OWNED_POOL_SLOTS"])
        self.assertEqual(routed, "/Applications/Xcode_27.2.app")
        self.assertIn("xcode-pin-missing", warning)

    def test_many_queued_on_light_and_none_free_never_picks_light(self):
        # 2026-10-01 04:15Z: 25 jobs queued on the light family (14 root, 6
        # plain, 5 side), its 3 online runners busy and 1 offline, and every std
        # mini busy. #16306's admission still went to light and waited an hour.
        runners = [light_runner(i, busy=True) for i in range(3)] + [light_runner(3, busy=False, status="offline")]
        runners += [std_runner(i, busy=True) for i in range(12)]
        pools = {"glaeda-root-light-xcode-26.6": {"queued": 14, "running": 1},
                 LIGHT: {"queued": 6, "running": 2},
                 "glaeda-side-light-xcode-26.6": {"queued": 5, "running": 1},
                 STD: {"queued": 4, "running": 3},
                 picker.BLACKSMITH[0]: {"queued": 0, "running": 2},
                 picker.BLACKSMITH[1]: {"queued": 0, "running": 4}}
        choice = picker.pick(observed(runners, pools))
        self.assertFalse(choice.owned, choice)
        self.assertNotEqual(choice.label, LIGHT)
        self.assertTrue(choice.label.startswith("blacksmith-"), choice)

    def test_idle_runners_do_not_count_while_their_family_has_a_queue(self):
        # Two light runners idle, but six jobs queued on the light root label:
        # they take those runners first.
        runners = [light_runner(0, busy=False), light_runner(1, busy=False), light_runner(2, busy=True)]
        pools = {"glaeda-root-light-xcode-26.6": {"queued": 6, "running": 1}}
        state = observed(runners, pools, jobs=1)
        light = next(pool for pool in state.owned if pool.label == LIGHT)
        self.assertEqual((light.available, light.queued), (0, 6))
        self.assertFalse(picker.pick(state).owned)
        # With the queue drained, the idle runners take the run.
        self.assertEqual(picker.pick(observed(runners, {}, jobs=1)).label, LIGHT)

    def test_std_is_preferred_over_light(self):
        runners = [light_runner(i, busy=False) for i in range(4)] + [std_runner(i, busy=False) for i in range(6)]
        self.assertEqual(picker.pick(observed(runners, {}, jobs=4)).label, STD)

    def test_without_a_runners_read_no_owned_pool_is_eligible(self):
        state = observed([], {}, runners_error=OSError("HTTP Error 403"))
        self.assertEqual(state.owned, ())
        self.assertFalse(picker.pick(state).owned)
        # No token at all: no live read either.
        offline = picker.observe(token="", repository="manaflow-ai/cmux", jobs=1, env=OWNED_ENV, fork=False)
        self.assertFalse(picker.pick(offline).owned)

    def test_blacksmith_load_comes_from_the_snapshot(self):
        pools = {picker.BLACKSMITH[0]: {"queued": 7, "running": 5, "reserved_queued": 1},
                 picker.BLACKSMITH[1]: {"queued": 2, "running": 10}}
        state = observed([], pools, runners_error=OSError("no runners"))
        by_label = {pool.label: pool for pool in state.blacksmith}
        self.assertEqual((by_label[picker.BLACKSMITH[0]].queued, by_label[picker.BLACKSMITH[0]].reserved), (7, 1))
        self.assertEqual(by_label[picker.BLACKSMITH[1]].running, 10)
        # A label holding queued release work is never picked while another label is not held.
        self.assertNotEqual(picker.pick(state).label, picker.BLACKSMITH[0])

    def test_logged_picker_inputs_use_unreserved_slots(self):
        # Janitor snapshots at 00:32 and 00:52 had ordinary CI jobs falsely
        # counted as reservations. The two real nightly jobs consume only
        # two 6vcpu-26 slots; PRs can still use any remaining capacity.
        at_0032 = picker.State(
            jobs=5,
            blacksmith=(
                pool(picker.BLACKSMITH[0], 5, running=5, queued=7),
                pool(picker.BLACKSMITH[1], 10, running=10, queued=43, reserved=2),
                pool(picker.BLACKSMITH[2], 10, running=8, queued=13),
            ),
        )
        self.assertEqual(picker.pick(at_0032).label, picker.BLACKSMITH[2])

        at_0052 = picker.State(
            jobs=3,
            blacksmith=(
                pool(picker.BLACKSMITH[0], 5, running=4, queued=1),
                pool(picker.BLACKSMITH[1], 10, running=10, queued=37, reserved=2),
                pool(picker.BLACKSMITH[2], 10, running=7, queued=4),
            ),
        )
        self.assertEqual(picker.pick(at_0052).label, picker.BLACKSMITH[2])

    def test_an_owned_pick_names_a_blacksmith_retry_runner(self):
        """github-actions[bot]'s rescue attempt 3 takes pr_retry_runner; the owned label kept it queued."""
        runners = [std_runner(i, busy=False) for i in range(6)]
        pools = {picker.BLACKSMITH[0]: {"queued": 9, "running": 5}}
        choice = picker.pick(observed(runners, pools, jobs=4))
        self.assertEqual(choice.label, STD)
        values = picker.write_outputs(choice, 4, env=OWNED_ENV)
        self.assertEqual(values["runner"], STD)
        self.assertEqual(values["retry_runner"], picker.BLACKSMITH[1])
        self.assertTrue(values["retry_runner"].startswith("blacksmith-"))


class ApiBudgetTests(unittest.TestCase):
    """main() spends no GitHub request it cannot use (ci.yml runs it on every pull request push)."""

    def run_main(self, env):
        calls = []

        class Recording(picker.LiveState):
            def runners(self):
                calls.append("runners")
                return []

            def snapshot(self):
                calls.append("snapshot")
                return None

        original = picker.LiveState
        picker.LiveState = Recording
        try:
            with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
                picker.main([], env={"GITHUB_REPOSITORY": "manaflow-ai/cmux", **OWNED_ENV, **env})
        finally:
            picker.LiveState = original
        return calls

    def test_a_run_with_no_macos_jobs_reads_nothing(self):
        # A feat-cmux-next pull request: next-route sets every macOS route false.
        calls = self.run_main({"GH_TOKEN": "g", "ROUTE_TOKEN": "r", "RUN_MACOS": "false",
                               "RUN_SWIFT_PACKAGES": "false", "RUN_RELEASE_BUILD": "false"})
        self.assertEqual(calls, [])

    def test_without_the_routing_token_the_org_runners_are_not_listed(self):
        # GITHUB_TOKEN always gets a 403 from /orgs/*/actions/runners.
        self.assertEqual(self.run_main({"GH_TOKEN": "g", "RUN_MACOS": "true"}), ["snapshot"])

    def test_the_routing_token_lists_the_org_runners(self):
        self.assertCountEqual(self.run_main({"GH_TOKEN": "g", "ROUTE_TOKEN": "r", "RUN_MACOS": "true"}),
                              ["runners", "snapshot"])

    def test_observe_fetches_runners_and_snapshot_concurrently(self):
        import threading

        barrier = threading.Barrier(2, timeout=5.0)

        class Concurrent(picker.LiveState):
            def runners(self):
                barrier.wait()
                return [std_runner(0, busy=False)]

            def snapshot(self):
                barrier.wait()
                return {"pools": {picker.BLACKSMITH[0]: {"queued": 1, "running": 2}}}

        original = picker.LiveState
        picker.LiveState = Concurrent
        try:
            state = picker.observe(token="tok", repository="manaflow-ai/cmux", jobs=1, env=OWNED_ENV, fork=False)
        finally:
            picker.LiveState = original
        self.assertTrue(state.owned)
        by_label = {p.label: p for p in state.blacksmith}
        self.assertEqual((by_label[picker.BLACKSMITH[0]].queued, by_label[picker.BLACKSMITH[0]].running), (1, 2))

    def test_org_runners_fallback_fetches_remaining_pages_concurrently(self):
        import threading

        barrier = threading.Barrier(2, timeout=5.0)

        class Paged(picker.LiveState):
            def _group_runners(self):
                raise RuntimeError("group unread")

            def _get(self, path):
                page = int(path.rsplit("page=", 1)[1])
                if page > 1:
                    barrier.wait()
                count = 100 if page < 3 else 15
                start = (page - 1) * 100
                return {
                    "total_count": 215,
                    "runners": [{"id": start + i, "status": "online", "busy": False, "labels": []} for i in range(count)],
                }

        with contextlib.redirect_stderr(io.StringIO()):
            found = Paged("tok", "manaflow-ai/cmux").runners()
        self.assertEqual([item["id"] for item in found], list(range(215)))


class LiveReaderTests(unittest.TestCase):
    def test_the_minis_come_from_their_runner_group_not_the_org_pages(self):
        """2,862 org runners on 2026-10-27: the org pages held no mini, so every owned pool read offline."""
        minis = [{"id": index, "status": "online", "busy": False,
                  "labels": [{"name": "glaeda-std-xcode-26.6"}]} for index in range(3)]

        class Grouped(picker.LiveState):
            def _group_runners(self):
                return minis

            def _get(self, path):
                raise AssertionError(f"read the org-wide pages: {path}")

        self.assertEqual(Grouped("token", "manaflow-ai/cmux").runners(), minis)
        self.assertIn("runner-groups", (ROOT / "scripts/ci/pr_runner_pool.py").read_text())

    def test_a_mini_past_page_ten_of_the_org_list_is_still_read(self):
        """More than MAX_RUNNER_PAGES * 100 org runners, the minis only in the glaeda-minis group:
        the minis are still read, and an owned pick takes them (2026-10-27, 2,862 org runners)."""
        org = [runner(f"blacksmith-{index}", ["blacksmith-6vcpu-macos-26"], busy=True)
               for index in range(picker.MAX_RUNNER_PAGES * 100 + 400)]
        minis = [std_runner(index, busy=False) for index in range(6)]
        for index, item in enumerate(org + minis):
            item["id"] = index
        org_tail = org + minis  # the org-wide list holds the minis only past page MAX_RUNNER_PAGES

        def page_of(items, path):
            page = int(path.rsplit("page=", 1)[1]) if "page=" in path else 1
            return {"runners": items[(page - 1) * 100: page * 100]}

        def group_api(_self, path):
            if "/runner-groups?" in path:
                return {"runner_groups": [{"id": 7, "name": "glaeda-minis"}]}
            if "/runner-groups/7/runners" in path:
                return page_of(minis, path)
            if path.startswith("/repos/"):
                return {"runners": []}
            raise AssertionError(path)

        class Live(picker.LiveState):
            def _get(self, path):
                return page_of(org_tail, path)

        sys.path.insert(0, str(ROOT / "scripts/ci"))
        import pr_runner_pool

        with mock.patch.object(pr_runner_pool.GitHub, "get_api", group_api):
            read = Live("token", "manaflow-ai/cmux").runners()
        self.assertEqual({item["name"] for item in read}, {item["name"] for item in minis})
        # The old org-wide read stops at MAX_RUNNER_PAGES and never sees a mini.
        with mock.patch.object(pr_runner_pool.GitHub, "get_api", side_effect=RuntimeError("no group")):
            fallback = Live("token", "manaflow-ai/cmux").runners()
        self.assertEqual(len(fallback), picker.MAX_RUNNER_PAGES * 100)
        self.assertFalse(any(item["name"].startswith("std-") for item in fallback))
        # observe() over the group read: the owned pool is online and picked.
        self.assertEqual(picker.pick(observed(read, {}, jobs=1)).label, STD)
        self.assertFalse(picker.pick(observed(fallback, {}, jobs=1)).owned)

    def test_live_reader_reads_the_org_runners_once(self):
        class Fake(picker.LiveState):
            def __init__(self):
                super().__init__("token", "manaflow-ai/cmux")
                self.paths = []

            def _group_runners(self):
                raise RuntimeError("group unread")

            def _get(self, path):
                self.paths.append(path)
                return {"runners": []}

        api = Fake()
        self.assertEqual(api.runners(), [])
        self.assertEqual(len(api.paths), 1)
        self.assertIn("/orgs/manaflow-ai/actions/runners", api.paths[0])

    def test_outputs_keep_workflow_contract_for_owned_choice(self):
        values = picker.write_outputs(
            picker.Choice("glaeda-std-xcode-26.6", "owned", owned=True), 3,
            env={"RUN_MACOS": "true", "RUN_FULL_SUITE": "true", "RUN_CLI": "true"})
        self.assertEqual(values["runner"], "glaeda-std-xcode-26.6")
        self.assertEqual(values["persistent"], "true")
        self.assertEqual(values["jobs"], "3")
        self.assertIn(" admission ", values["owned_jobs"])
        self.assertIn(" shard-8 ", values["owned_jobs"])
        self.assertIn(" cli-product ", values["owned_jobs"])

        values = picker.write_outputs(
            picker.Choice("glaeda-std-xcode-26.6", "owned", owned=True), 1,
            env={"RUN_MACOS": "true", "CI_OWNED_POOL_SLOTS": '{"glaeda-std-xcode-26.6": 8, "glaeda-root-std-xcode-26.6": 2}'})
        self.assertEqual(values["root_runner"], "glaeda-root-std-xcode-26.6")
        self.assertEqual(values["admission_runner"], '["glaeda-root-std-xcode-26.6"]')

    def test_outputs_preserve_aws_namespace_for_root_and_side_labels(self):
        choice = picker.Choice("glaeda-aws-std-xcode-26.3", "owned", owned=True)
        values = picker.write_outputs(choice, 1, env={
            "RUN_MACOS": "true",
            "CI_OWNED_POOL_SLOTS": json.dumps({
                "glaeda-aws-std-xcode-26.3": 8,
                "glaeda-aws-root-std-xcode-26.3": 2,
                "glaeda-aws-side-std-xcode-26.3": 6,
            }),
        })
        self.assertEqual(values["root_runner"], "glaeda-aws-root-std-xcode-26.3")
        self.assertEqual(values["side_runner"], "glaeda-aws-side-std-xcode-26.3")
        self.assertEqual(values["admission_runner"], '["glaeda-aws-root-std-xcode-26.3"]')

    def test_an_overflow_run_compiles_on_a_free_12vcpu_slot(self):
        """Compile admission is the critical leg; on 6vcpu it takes about 18 min, on 12vcpu about 10."""
        large, small, mac15 = picker.BLACKSMITH
        state = picker.State(jobs=3, blacksmith=(pool(large, 5, 3), pool(small, 10), pool(mac15, 10)))
        choice = picker.pick(state)
        self.assertEqual((choice.label, choice.admission_label), (small, large))
        values = picker.write_outputs(choice, 3, env={"RUN_MACOS": "true"})
        self.assertEqual(values["runner"], small)
        self.assertEqual(values["retry_runner"], small)
        self.assertEqual(values["admission_runner"], json.dumps([large]))
        # No compile, nothing to move.
        self.assertEqual(picker.write_outputs(choice, 3, env={"RUN_CLI": "true"})["admission_runner"], "")

    def test_the_compile_stays_put_without_a_free_12vcpu_slot(self):
        large, small, mac15 = picker.BLACKSMITH
        for busy in (pool(large, 5, 5), pool(large, 5, 4, reserved=1)):
            choice = picker.pick(picker.State(jobs=3, blacksmith=(busy, pool(small, 10), pool(mac15, 10))))
            self.assertEqual((choice.label, choice.admission_label), (small, ""), busy)
        # A run that fits 12vcpu already compiles there.
        choice = picker.pick(picker.State(jobs=2, blacksmith=(pool(large, 5), pool(small, 10))))
        self.assertEqual((choice.label, choice.admission_label), (large, ""))

    def test_owned_runs_and_the_macos_15_pool_never_borrow_12vcpu(self):
        large, small, mac15 = picker.BLACKSMITH
        owned = picker.pick(picker.State(jobs=2, owned=(pool("glaeda-std-xcode-26.6", 8, free=2),),
                                         blacksmith=(pool(large, 5), pool(small, 10)), owned_enabled=True))
        self.assertEqual(owned.admission_label, "")
        # The macOS 15 pool runs another Xcode; its product must come from that Xcode.
        older = picker.pick(picker.State(jobs=4, blacksmith=(pool(large, 5, 3), pool(small, 10, 10),
                                                             pool(mac15, 10, xcode_app="/Applications/Xcode_26.3.app"))))
        self.assertEqual((older.label, older.admission_label), (mac15, ""))
        # A fork is placed on its own route.
        fork = picker.pick(picker.State(jobs=3, fork=True, blacksmith=(pool(large, 5, 3), pool(small, 10))))
        self.assertEqual(fork.admission_label, "")

    def test_the_compile_route_takes_the_overflow_admission_runner_on_attempt_one(self):
        workflow = (ROOT / ".github/workflows/ci-macos.yml").read_text()
        borrowed = ("!contains(inputs.pr_owned_jobs, ' admission ')) && (github.run_attempt == 1 && "
                    "!contains(inputs.pr_owned_jobs, ' admission ') && inputs.pr_admission_runner && "
                    "fromJSON(inputs.pr_admission_runner){index} || inputs.pr_retry_runner)")
        # runs-on takes the list; the product's runner output names its label.
        self.assertEqual(workflow.count(borrowed.format(index="")), 1)
        self.assertEqual(workflow.count(borrowed.format(index="[0]")), 1)

    def test_full_suite_release_build_keeps_swift_package_off_the_minis(self):
        """swift-package-tests builds the SDK 15 helper there, which the minis cannot."""
        owned = picker.Choice("glaeda-std-xcode-26.6", "owned", owned=True)
        helper = picker.write_outputs(owned, 3, env={
            "RUN_MACOS": "true", "RUN_FULL_SUITE": "true",
            "RUN_SWIFT_PACKAGES": "true", "RUN_RELEASE_BUILD": "true"})
        self.assertNotIn(" swift-package ", helper["owned_jobs"])
        self.assertIn(" release-build ", helper["owned_jobs"])

        routed = picker.write_outputs(owned, 1, env={
            "RUN_MACOS": "true", "RUN_SWIFT_PACKAGES": "true"})
        self.assertIn(" swift-package ", routed["owned_jobs"])

    def test_only_explicitly_allowed_fork_can_use_owned_pool(self):
        runners = [std_runner(i, busy=False) for i in range(2)]
        trusted = observed(runners, {}, jobs=1, env={**OWNED_ENV, "CI_PR_POOL_FORK_ALLOWED": "1"})
        untrusted = dataclasses.replace(trusted, fork=True)
        self.assertTrue(picker.pick(trusted).owned)
        self.assertFalse(picker.pick(untrusted).owned)


class AQueuedReleaseBuildHoldsItsLabel(unittest.TestCase):
    """One queued app FFI release build (the janitor's reserved_queued) keeps pull request runs off its label on
    both paths: the free-slot pick and the least-loaded fallback. 2026-11-10: run 42833220418's build queued 66
    minutes on blacksmith-6vcpu-macos-26 while pull request runs kept taking that label's free slots."""

    def test_the_free_slot_path_skips_a_held_label_with_room(self):
        large, small, mac15 = picker.BLACKSMITH
        state = picker.State(jobs=1, blacksmith=(pool(large, 5, running=5), pool(small, 10, running=2, reserved=1),
                                                 pool(mac15, 10, running=1)))
        self.assertEqual(pool(small, 10, running=2, reserved=1).unreserved_available, 0)
        self.assertNotEqual(picker.pick(state).label, small)

    def test_the_least_loaded_fallback_skips_a_held_label(self):
        large, small, mac15 = picker.BLACKSMITH
        # Every label is full, and the held one is the least loaded: before, the fallback took it.
        state = picker.State(jobs=1, blacksmith=(pool(large, 5, running=5, queued=9),
                                                 pool(small, 10, running=10, queued=1, reserved=1),
                                                 pool(mac15, 10, running=10, queued=9)))
        self.assertNotEqual(picker.pick(state).label, small)

    def test_the_admission_borrow_and_the_retry_runner_skip_a_held_label(self):
        large, small, mac15 = picker.BLACKSMITH
        choice = picker.pick(picker.State(jobs=3, blacksmith=(pool(large, 5, reserved=1), pool(small, 10),
                                                              pool(mac15, 10))))
        self.assertEqual((choice.label, choice.admission_label), (small, ""))

    def test_a_snapshot_reservation_reaches_the_pick(self):
        large, small, mac15 = picker.BLACKSMITH
        pools = {large: {"queued": 3, "running": 5}, small: {"queued": 1, "running": 2, "reserved_queued": 1},
                 mac15: {"queued": 4, "running": 10}}
        state = observed([], pools, runners_error=OSError("no runners"))
        self.assertNotEqual(picker.pick(state).label, small)

    def test_with_every_label_held_a_run_still_gets_one(self):
        held = tuple(pool(label, 10, running=10, reserved=1) for label in picker.BLACKSMITH)
        self.assertIn(picker.pick(picker.State(jobs=1, blacksmith=held)).label, picker.BLACKSMITH)

    def test_a_moving_held_label_wins_over_stalled_unheld_ones(self):
        large, small, mac15 = picker.BLACKSMITH
        # Dropping the held label first left only the stalled ones, so the run took the dead 12 vCPU label and
        # stayed queued there after the reservation cleared.
        state = picker.State(jobs=1, blacksmith=(
            dataclasses.replace(pool(large, 5, running=0, queued=1), stalled=True),
            pool(small, 10, running=10, queued=3, reserved=1),
            dataclasses.replace(pool(mac15, 10, running=0, queued=1), stalled=True)))
        self.assertEqual(picker.pick(state).label, small)

    def test_with_every_moving_label_held_a_run_takes_a_held_moving_label_over_a_dead_one(self):
        large, small, mac15 = picker.BLACKSMITH
        # The dead label is the only unheld one. Filtering reservations first left only it, so the run went to a
        # label that was not moving.
        dead = dataclasses.replace(pool(large, 5, running=0, queued=4), stalled=True)
        state = picker.State(jobs=1, blacksmith=(dead, pool(small, 10, running=10, queued=2, reserved=1),
                                                 pool(mac15, 10, running=10, queued=5, reserved=1)))
        self.assertEqual(picker.pick(state).label, small)



class ExpectedWaitAdmissionTests(unittest.TestCase):
    """An owned pool the probe's RUNNER_POOLS `_admission` verdict calls saturated is skipped (cmuxterm-hq#16113)."""

    NOW = dt.datetime(2026, 11, 20, 18, 0, tzinfo=dt.timezone.utc)

    def pools(self, at=None, **saturated):
        at = at or self.NOW
        return json.dumps({"linux": "blacksmith-4vcpu-ubuntu-2404",
                           "_admission": {"at": at.strftime("%Y-%m-%dT%H:%M:%SZ"), "target_s": 300,
                                          "pools": {STD: {"saturated": saturated.get("std", True)}}}})

    def state(self, band=picker.PRIORITY_PR, saturated=frozenset({STD})):
        return picker.State(jobs=1, owned=(pool(STD, 8, free=8), pool(LIGHT, 4, free=4)),
                            blacksmith=(pool(picker.BLACKSMITH[1], 10),), owned_enabled=True, band=band,
                            saturated=saturated)

    def test_a_saturated_owned_pool_takes_the_next_rung(self):
        self.assertEqual(picker.pick(self.state()).label, LIGHT)
        both = self.state(saturated=frozenset({STD, LIGHT}))
        self.assertEqual(picker.pick(both).label, picker.BLACKSMITH[1])
        self.assertEqual(picker.pick(self.state(saturated=frozenset())).label, STD)

    def test_nightly_and_promote_never_skip_an_owned_pool(self):
        for band in (picker.PRIORITY_NIGHTLY, picker.PRIORITY_PROMOTE):
            with self.subTest(band=band):
                self.assertEqual(picker.pick(self.state(band=band)).label, STD)

    def test_only_a_fresh_saturated_verdict_counts(self):
        self.assertEqual(picker.saturated_labels(self.pools(), now=self.NOW), frozenset({STD}))
        self.assertEqual(picker.saturated_labels(self.pools(std=False), now=self.NOW), frozenset())
        stale = self.NOW - dt.timedelta(minutes=picker.VERDICT_MAX_MINUTES + 1)
        self.assertEqual(picker.saturated_labels(self.pools(at=stale), now=self.NOW), frozenset())
        future = self.NOW + dt.timedelta(hours=1)
        self.assertEqual(picker.saturated_labels(self.pools(at=future), now=self.NOW), frozenset())
        for raw in (None, "", "not json", "[]", '{"_admission": "x"}', '{"_admission": {"pools": {}}}',
                    '{"_admission": {"at": "nope", "pools": {}}}'):
            with self.subTest(raw=raw):
                self.assertEqual(picker.saturated_labels(raw, now=self.NOW), frozenset())

    def test_state_from_reads_the_verdict_from_runner_pools(self):
        with mock.patch.object(picker, "saturated_labels", return_value=frozenset({STD})) as read:
            state = picker.state_from(jobs=1, env={"RUNNER_POOLS": self.pools()}, fork=False, runners=None,
                                      snapshot=None, fallback=picker.BLACKSMITH[1], owned_enabled=True)
        read.assert_called_once_with(self.pools())
        self.assertEqual(state.saturated, frozenset({STD}))
        no_env = picker.state_from(jobs=1, env={}, fork=False, runners=None, snapshot=None,
                                   fallback=picker.BLACKSMITH[1], owned_enabled=True)
        self.assertEqual(no_env.saturated, frozenset())

    def test_ci_passes_runner_pools_to_the_picker(self):
        text = (ROOT / ".github" / "workflows" / "ci.yml").read_text(encoding="utf-8")
        step = text[:text.index("run: python3 scripts/ci/simple_pool_picker.py")]
        step = step[step.rindex("env:"):]
        self.assertIn("RUNNER_POOLS: ${{ vars.RUNNER_POOLS }}", step)


if __name__ == "__main__":
    unittest.main()
