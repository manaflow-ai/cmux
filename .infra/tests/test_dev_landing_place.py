#!/usr/bin/env python3
"""Every feat-cmux-next landing compiles the DEV Release app at once, on the owned Mac whose cache is nearest.

scripts/ci/dev_landing_place.py picks the runner for cmux-next.yml's dev-landing-compile: a free
owned root runner on the host whose holder record (cmux-next-dev-cas-holder-<host>) names the
nearest commit, else any free owned runner, else no compile after about two minutes. These pin
the picker's rules against fake runner listings and a real git history, and the holder
record script (dev-cas-holder.sh). tests/test_cmux_next_dev_landing_workflow.py pins the
workflow's wiring.
"""
from __future__ import annotations

import base64
import contextlib
import datetime as dt
import gzip
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))

import dev_landing_place as place  # noqa: E402
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

SIDE = "glaeda-side-std-xcode-26.6"
ROOT_LABEL = "glaeda-root-std-xcode-26.6"
REPO_ID = "42"


def runner(name: str, *labels: str, busy: bool = False, status: str = "online") -> dict:
    return {"name": name, "busy": busy, "status": status, "labels": [{"name": label} for label in labels]}


def root_runner(name: str, **kwargs) -> dict:
    return runner(name, ROOT_LABEL, place.static_label(name), **kwargs)


def holder(host: str, sha: str, created: str, *, branch: str = "feat-cmux-next", repo: str = REPO_ID,
           expired: bool = False) -> dict:
    return {"name": place.HOLDER_PREFIX + host, "expired": expired, "created_at": created,
            "workflow_run": {"id": 1, "repository_id": repo, "head_repository_id": repo,
                             "head_branch": branch, "head_sha": sha}}


class History:
    """A linear history c0..c9 in a scratch repository."""

    def __init__(self, directory: Path):
        self.path = str(directory)
        git = ["git", "-C", self.path, "-c", "user.name=t", "-c", "user.email=t@t"]
        subprocess.run(["git", "init", "-q", self.path], check=True)
        self.commits = []
        for index in range(10):
            subprocess.run(git + ["commit", "-q", "--allow-empty", "-m", f"c{index}"], check=True)
            self.commits.append(subprocess.run(["git", "-C", self.path, "rev-parse", "HEAD"],
                                               capture_output=True, text=True, check=True).stdout.strip())


class PickerTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.history = History(Path(temp.name))
        self.head = self.history.commits[-1]

    def env(self, **overrides) -> dict:
        env = {"SIDE_LABEL": SIDE, "SHA": self.head, "GITHUB_REPOSITORY_ID": REPO_ID,
               "GAP_REPO": self.history.path, "WAIT_SECONDS": "120", "POLL_SECONDS": "30"}
        env.update(overrides)
        return env

    def run_place(self, runners, holders: dict[str, list[dict]] | None = None, **overrides):
        reads = []

        def read_runners():
            reads.append(1)
            if isinstance(runners, Exception):
                raise runners
            return runners(len(reads)) if callable(runners) else runners

        now = [0.0]
        result = place.place(self.env(**overrides), read_runners, lambda host: (holders or {}).get(host, []),
                             sleep=lambda seconds: now.__setitem__(0, now[0] + seconds), clock=lambda: now[0])
        return result, len(reads)

    def test_host_and_static_label_match_glaeda(self):
        self.assertEqual(place.host_of("cmux74-glaeda-2"), "cmux74")
        self.assertEqual(place.host_of("cmux55s-glaeda-3"), "cmux55s")
        self.assertEqual(place.host_of("cmux75-glaeda"), "cmux75")
        self.assertEqual(place.host_of("cmux74-2"), "cmux74")
        self.assertEqual(place.host_of("cmux75"), "cmux75")
        self.assertEqual(place.static_label("CMUX74-glaeda-1"), "glaeda-runner-cmux74-glaeda-1")

    def test_the_nearest_free_host_is_pinned(self):
        runners = [root_runner("cmux74-glaeda-1"), root_runner("cmux72s-glaeda-1"),
                   runner("cmux73-glaeda-4", SIDE)]
        holders = {"cmux74": [holder("cmux74", self.history.commits[2], "2026-10-26T10:00:00Z")],
                   "cmux72s": [holder("cmux72s", self.history.commits[8], "2026-10-26T09:00:00Z")]}
        result, _ = self.run_place(runners, holders)
        self.assertEqual(json.loads(result["runs_on"]), [ROOT_LABEL, "glaeda-runner-cmux72s-glaeda-1"])
        self.assertEqual((result["pool"], result["host"], result["gap"]), ("owned", "cmux72s", "1"))
        self.assertEqual(result["runner_label"], ROOT_LABEL)

    def test_only_trusted_feat_cmux_next_records_count_and_the_newest_wins(self):
        commits = self.history.commits
        records = [holder("cmux74", commits[9], "2026-10-26T12:00:00Z", branch="attacker-branch"),
                   holder("cmux74", commits[9], "2026-10-26T12:00:00Z", repo="999"),
                   holder("cmux74", commits[9], "2026-10-26T12:00:00Z", expired=True),
                   holder("cmux74", commits[3], "2026-10-26T11:00:00Z"),
                   holder("cmux74", commits[1], "2026-10-26T10:00:00Z")]
        self.assertEqual(place.holder_sha(records, "cmux74", REPO_ID), commits[3])
        self.assertEqual(place.holder_sha(records, "cmux72", REPO_ID), "")

    def test_a_newer_holder_counts_its_distance_too(self):
        self.assertEqual(place.git_distance(self.history.path, self.history.commits[9], self.history.commits[7]), 2)
        self.assertEqual(place.git_distance(self.history.path, "f" * 40, self.head), None)

    def test_without_a_near_cache_a_free_side_runner_then_a_free_root_runner(self):
        result, _ = self.run_place([root_runner("cmux74-glaeda-1"), runner("cmux73-glaeda-4", SIDE)])
        self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (SIDE, "owned"))
        result, _ = self.run_place([root_runner("cmux74-glaeda-1"), runner("cmux73-glaeda-4", SIDE, busy=True)])
        self.assertEqual(json.loads(result["runs_on"]), [ROOT_LABEL, "glaeda-runner-cmux74-glaeda-1"])

    def test_busy_offline_and_unpinnable_runners_are_not_free(self):
        roots, sides = place.free_runners([
            root_runner("a-glaeda-1", busy=True), root_runner("b-glaeda-1", status="offline"),
            runner("c-glaeda-1", ROOT_LABEL), runner("d-glaeda-2", "glaeda-side-light-xcode-26.6")], SIDE)
        self.assertEqual((roots, sides), ([], []))

    def test_no_free_owned_mac_for_two_minutes_compiles_nothing(self):
        # Never Blacksmith macOS: a landing compile only warms a host tree, which a VM does not keep.
        result, reads = self.run_place([root_runner("cmux74-glaeda-1", busy=True)])
        self.assertEqual((result["runs_on"], result["runner_label"], result["pool"]), ("", "", "none"))
        self.assertEqual(reads, 5, "looks at t=0,30,60,90,120 and no later")
        self.assertFalse(hasattr(place, "overflow_label"))

    def test_a_mac_freed_during_the_wait_is_taken(self):
        def runners(read):
            return [runner("cmux73-glaeda-4", SIDE, busy=read < 3)]
        result, reads = self.run_place(runners)
        self.assertEqual((json.loads(result["runs_on"]), reads), (SIDE, 3))

    def test_unreadable_runners_and_owned_off_compile_nothing_at_once(self):
        result, reads = self.run_place(RuntimeError("HTTP 403"))
        self.assertEqual((result["runs_on"], result["pool"], reads), ("", "none", 1))
        result, reads = self.run_place([], SIDE_LABEL="blacksmith-6vcpu-macos-26")
        self.assertEqual((result["runs_on"], result["pool"], reads), ("", "none", 0))

    def test_other_landings_in_flight_are_not_placed_on_again(self):
        now = place.dt.datetime(2026, 10, 26, 12, tzinfo=place.dt.timezone.utc)
        runs = [{"id": 7, "created_at": "2026-10-26T11:58:00Z"}, {"id": 8, "created_at": "2026-10-26T11:59:00Z"},
                {"id": 9, "created_at": "2026-10-26T10:00:00Z"}, {"id": 10, "created_at": "2026-10-26T11:59:30Z"}]
        jobs = {7: [{"name": place.COMPILE_JOB, "status": "queued",
                     "labels": [ROOT_LABEL, place.static_label("cmux74-glaeda-1")]}],
                8: [{"name": place.COMPILE_JOB, "status": "in_progress", "runner_name": "cmux72-glaeda-3"},
                    {"name": "cmux-scheme-compile", "status": "in_progress", "runner_name": "cmux75-glaeda-1"}],
                9: [{"name": place.COMPILE_JOB, "status": "queued", "labels": [place.static_label("old-glaeda-1")]}],
                10: [{"name": place.COMPILE_JOB, "status": "queued", "labels": [place.static_label("self-glaeda-1")]}]}
        taken, busy = place.in_flight(runs, lambda run_id: jobs[run_id], "10", now)
        self.assertEqual((taken, busy), ({place.static_label("cmux74-glaeda-1")}, {"cmux72"}))
        runners = [root_runner("cmux74-glaeda-1"), root_runner("cmux72-glaeda-1"), root_runner("cmux71-glaeda-1")]
        holders = {host: [holder(host, self.history.commits[8], "2026-10-26T10:00:00Z")] for host in ("cmux74", "cmux72")}
        result = place.place(self.env(), lambda: runners, lambda host: holders.get(host, []), lambda: (taken, busy),
                             sleep=lambda seconds: None, clock=lambda: 0.0)
        self.assertEqual(json.loads(result["runs_on"]), [ROOT_LABEL, place.static_label("cmux71-glaeda-1")])

    def test_a_holder_missing_from_the_history_is_fetched(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        bare = str(Path(temp.name) / "bare.git")
        git_fixture_env.init_repo(bare, "--bare")
        subprocess.run(["git", "-C", bare, "fetch", "-q", self.history.path, self.history.commits[5]], check=True)
        # c9 is newer than the landing's c5: not in its history until the holder is fetched.
        self.assertIsNone(place.git_distance(bare, self.history.commits[9], self.history.commits[5]))
        self.assertEqual(place.git_distance(bare, self.history.commits[9], self.history.commits[5],
                                            self.history.path), 4)

    def test_gap_prints_the_distance_or_nothing(self):
        def gap(*args):
            return subprocess.run([sys.executable, "-I", str(ROOT / "scripts/ci/dev_landing_place.py"), "gap", *args],
                                  capture_output=True, text=True, check=True,
                                  env=git_fixture_env.fixture_env({"GAP_REMOTE": self.history.path, "PATH": "/usr/bin:/bin"}), stdin=subprocess.DEVNULL).stdout.strip()
        commits = self.history.commits
        self.assertEqual(gap(commits[6], commits[9]), "3")
        self.assertEqual(gap(commits[9], commits[9]), "0")
        self.assertEqual(gap("", commits[9]), "")
        self.assertEqual(gap("f" * 40, commits[9]), "")


FRESH = "glaeda-dev-std-xcode-26.6"
SMALL, LARGE = "blacksmith-6vcpu-macos-26", "blacksmith-12vcpu-macos-26"
NOW = dt.datetime(2026, 11, 2, 10, 12, tzinfo=dt.timezone.utc)


def snapshot(waits: dict[str, int], age_minutes: int = 2) -> dict:
    """A queue janitor pool snapshot: each Blacksmith label's oldest queued job's wait, in minutes."""
    generated = (NOW - dt.timedelta(minutes=age_minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")
    return {"generated_at": generated, "label_started": {label: generated for label in waits},
            "pools": {label: {"queued": 1 if wait else 0, "oldest_queued_minutes": wait, "running": 1}
                      for label, wait in waits.items()}}


def slot(name: str, *, pinned: bool = True, **kwargs) -> dict:
    return runner(name, FRESH, *([place.static_label(name)] if pinned else []), **kwargs)


class DailyPickerTests(unittest.TestCase):
    """FRESH_LABEL set: a DEV daily's compile goes to the idle runner nearest its cache (dev-daily-place)."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.history = History(Path(temp.name))
        self.head = self.history.commits[-1]

    def env(self, **overrides) -> dict:
        env = {"SIDE_LABEL": SIDE, "SHA": self.head, "GITHUB_REPOSITORY_ID": REPO_ID, "GAP_REPO": self.history.path,
               "FRESH_LABEL": FRESH}
        env.update(overrides)
        return env

    def records(self, **gaps: int) -> dict[str, list[dict]]:
        """Holder records `gap` commits behind the head, by host."""
        return {host: [holder(host, self.history.commits[9 - gap], "2026-10-28T10:00:00Z")] for host, gap in gaps.items()}

    def daily(self, runners, holders, snapshot=None, **overrides) -> dict:
        """One placement. It never sleeps and never reads job lists: both raise here. `snapshot` is the queue
        janitor's pool snapshot the Blacksmith overflow reads (None: unread, an unverified pick)."""
        def read_runners():
            if callable(runners):
                return runners()
            return runners

        def never(*_):
            raise AssertionError("a DEV daily placement reads one runner listing and never waits")

        def overflow():
            return place.blacksmith_overflow(overrides.get("BLACKSMITH_CANDIDATE", ""), snapshot, NOW)

        def room(class_label, online):
            return place.owned_room(class_label, online, snapshot, NOW)
        return place.place(self.env(**overrides), read_runners, lambda host: holders.get(host, []),
                           read_in_flight=never, sleep=never, clock=lambda: 0.0, overflow=overflow, room=room)

    def test_the_nearest_pinned_slot_wins_over_a_farther_slot_and_root(self):
        runners = [slot("cmux8s-glaeda-2"), slot("cmux11s-glaeda-2"), root_runner("cmux11s-glaeda")]
        result = self.daily(runners, self.records(cmux8s=1, cmux11s=5))
        self.assertEqual(json.loads(result["runs_on"]), [FRESH, place.static_label("cmux8s-glaeda-2")])
        self.assertEqual((result["runner_label"], result["host"], result["gap"]), (FRESH, "cmux8s", "1"))

    def test_a_slot_before_a_root_at_equal_distance_and_a_nearer_root_before_a_farther_slot(self):
        result = self.daily([root_runner("cmux8s-glaeda"), slot("cmux8s-glaeda-2")], self.records(cmux8s=2))
        self.assertEqual(json.loads(result["runs_on"]), [FRESH, place.static_label("cmux8s-glaeda-2")])
        result = self.daily([root_runner("cmux8s-glaeda"), slot("cmux11s-glaeda-2")], self.records(cmux8s=1, cmux11s=2))
        self.assertEqual((json.loads(result["runs_on"]), result["runner_label"]),
                         ([ROOT_LABEL, place.static_label("cmux8s-glaeda")], ROOT_LABEL))

    def test_an_unpinned_slot_claims_its_host_only_as_the_one_idle_slot(self):
        # The other slot is busy, so the shared label resolves to this one runner.
        result = self.daily([slot("cmux8s-glaeda-2", pinned=False), slot("cmux11s-glaeda-2", busy=True)],
                            self.records(cmux8s=1))
        self.assertEqual((json.loads(result["runs_on"]), result["host"]), (FRESH, "cmux8s"))
        # Two idle unpinned slots: the label could land on either, so no host is claimed and nothing waits.
        idle_two = [slot("cmux8s-glaeda-2", pinned=False), slot("cmux11s-glaeda-2", pinned=False)]
        result = self.daily(idle_two, self.records(cmux8s=1, cmux11s=9))
        self.assertEqual((json.loads(result["runs_on"]), result["host"], result["gap"]), (FRESH, "", ""))
        # A pinned root on the warm host does claim it.
        result = self.daily(idle_two + [root_runner("cmux8s-glaeda")], self.records(cmux8s=1, cmux11s=9))
        self.assertEqual(json.loads(result["runs_on"]), [ROOT_LABEL, place.static_label("cmux8s-glaeda")])

    def test_an_occupied_host_counts_its_idle_slots_against_uniqueness(self):
        # cmux11s is occupied, but its idle unpinned slot can still take the shared label: no host is claimed
        # for cmux8s's slot, and the pinned root there wins.
        runners = [slot("cmux8s-glaeda-2", pinned=False), slot("cmux11s-glaeda-2", pinned=False),
                   runner("cmux11s-glaeda-3", SIDE, busy=True), root_runner("cmux8s-glaeda")]
        result = self.daily(runners, self.records(cmux8s=1, cmux11s=1))
        self.assertEqual(json.loads(result["runs_on"]), [ROOT_LABEL, place.static_label("cmux8s-glaeda")])

    def test_a_host_with_any_busy_runner_is_not_picked(self):
        # Whatever holds cmux8s's host lock (a push's compile, a landing's, a daily's) runs on one of its
        # runners; the busy flag is enough, whatever the job is called.
        runners = [root_runner("cmux8s-glaeda"), slot("cmux8s-glaeda-2"), runner("cmux8s-glaeda-3", SIDE, busy=True),
                   slot("cmux11s-glaeda-2")]
        result = self.daily(runners, self.records(cmux8s=0, cmux11s=6))
        self.assertEqual((json.loads(result["runs_on"]), result["host"]),
                         ([FRESH, place.static_label("cmux11s-glaeda-2")], "cmux11s"))

    def test_it_never_waits_for_a_busy_warm_host(self):
        result = self.daily([slot("cmux8s-glaeda-2", busy=True), slot("cmux11s-glaeda-2")], self.records(cmux8s=0, cmux11s=9))
        self.assertEqual(result["host"], "cmux11s")

    def test_without_a_claimable_warm_host_the_shared_slot_label_then_blacksmith_never_side(self):
        result = self.daily([slot("cmux8s-glaeda-2"), runner("cmux13s-glaeda-9", SIDE)], {})
        self.assertEqual((json.loads(result["runs_on"]), result["pool"], result["host"]), (FRESH, "owned", ""))
        # An idle side runner in the listing is no place in line: the side label's queue is handed out oldest first
        # (run 44941204257, 2026-11-21: 76 min behind about 130 PR jobs on it, then refused for capacity).
        result = self.daily([slot("cmux8s-glaeda-2", busy=True), runner("cmux13s-glaeda-9", SIDE)], self.records(cmux8s=1))
        self.assertEqual((json.loads(result["runs_on"]), result["runner_label"], result["pool"]), (SMALL, SMALL, "blacksmith"))
        result = self.daily([slot("cmux8s-glaeda-2", status="offline"), runner("cmux13s-glaeda-9", SIDE, busy=True)],
                            self.records(cmux8s=1))
        self.assertEqual((json.loads(result["runs_on"]), result["runner_label"], result["pool"]), (SMALL, SMALL, "blacksmith"))

    def test_with_nothing_owned_idle_it_overflows_to_a_moving_blacksmith_label_not_the_busy_dev_slot(self):
        # 2026-11-02: from 10:12Z 15 DEV daily compiles queued up to 1.5 h on glaeda-dev-std-xcode-26.6, whose two
        # runners were busy and offline: a label one or two runners serve is a reservation, and
        # every reservation has a fallback within minutes. Blacksmith macOS is the routing order's last resort.
        busy = [slot("cmux8s-glaeda-2", busy=True), slot("cmux11s-glaeda-2", status="offline"),
                runner("cmux13s-glaeda-9", SIDE, busy=True)]
        for snap, label in ((snapshot({SMALL: 0, LARGE: 0}), SMALL), (None, SMALL)):
            with self.subTest(snapshot=snap):
                result = self.daily(busy, self.records(cmux8s=1, cmux11s=0), snap)
                self.assertEqual((json.loads(result["runs_on"]), result["runner_label"], result["pool"], result["host"]),
                                 (label, label, "blacksmith", ""))
                self.assertNotEqual(json.loads(result["runs_on"]), FRESH)
        # 6 vCPU stalled with a job queued: 12 vCPU shares its pool and starts nothing while any job queues there
        # (hosted#1014), so the compile waits on the DEV slot, not behind the pool.
        result = self.daily(busy, self.records(cmux8s=1, cmux11s=0), snapshot({SMALL: 40, LARGE: 0}))
        self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (FRESH, "owned"))
        # The variable's size comes first while it moves.
        result = self.daily(busy, {}, snapshot({SMALL: 0, LARGE: 0}), BLACKSMITH_CANDIDATE=LARGE)
        self.assertEqual(json.loads(result["runs_on"]), LARGE)

    def test_only_with_every_blacksmith_label_stalled_it_waits_on_a_busy_dev_slot_not_behind_the_side_queue(self):
        # 2026-10-30: five DEV daily compiles queued on glaeda-side-std-xcode-26.6 from 13:55Z behind about 184 PR
        # and side jobs (GitHub hands a label's queue out oldest first), while the DEV slots, which admit only feed
        # work, ran DEV compiles. Waiting on the slot label puts it behind DEV work only.
        stalled = snapshot({SMALL: 49, LARGE: 30})
        result = self.daily([slot("cmux8s-glaeda-2", busy=True), slot("cmux9s-glaeda-2", status="offline"),
                             runner("cmux13s-glaeda-9", SIDE, busy=True)], self.records(cmux8s=1, cmux9s=0), stalled)
        self.assertEqual((json.loads(result["runs_on"]), result["runner_label"], result["pool"], result["host"]),
                         (FRESH, FRESH, "owned", ""))
        self.assertIn("DEV slot", result["reason"])
        # No DEV slot online either: the compile keeps its route.
        result = self.daily([slot("cmux8s-glaeda-2", status="offline"), runner("cmux13s-glaeda-9", SIDE, busy=True)],
                            {}, stalled)
        self.assertEqual((result["runs_on"], result["pool"]), ("", ""))

    def test_a_blacksmith_label_queued_at_its_slot_count_is_no_overflow_even_from_a_stale_snapshot(self):
        # 2026-11-17 04:42Z, cmux#44204's DEV Release compile (run 44018999063): no owned runner idle and no
        # snapshot under 15 min old, so it took blacksmith-6vcpu-macos-26 unverified and sat over an hour behind
        # 56 queued jobs on its 10 slots. A snapshot up to 45 min old still counts the queue against the slots.
        busy = [slot("cmux8s-glaeda-2", busy=True), runner("cmux13s-glaeda-9", SIDE, busy=True)]

        def counted(queued: dict[str, int], age_minutes: int) -> dict:
            snap = snapshot({label: 5 for label in queued}, age_minutes)
            for label, count in queued.items():
                snap["pools"][label]["queued"] = count
            return snap
        for age in (2, 30):
            with self.subTest(age=age):
                result = self.daily(busy, {}, counted({SMALL: 56, LARGE: 5}, age))
                self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (FRESH, "owned"))
                self.assertIn("DEV slot", result["reason"])
                # 12 vCPU under its own slot count is still no overflow while 6 vCPU queues in the shared pool.
                result = self.daily(busy, {}, counted({SMALL: 56, LARGE: 2}, age))
                self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (FRESH, "owned"))
        # Under its slot count it is still the overflow; a snapshot past 45 min counts nothing.
        result = self.daily(busy, {}, counted({SMALL: 9, LARGE: 5}, 2))
        self.assertEqual(json.loads(result["runs_on"]), SMALL)
        result = self.daily(busy, {}, counted({SMALL: 56, LARGE: 5}, 60))
        self.assertEqual(json.loads(result["runs_on"]), SMALL)

    def test_12_vcpu_is_no_overflow_while_any_blacksmith_macos_job_queues_in_its_shared_pool(self):
        # hosted#1014, 2026-11-27: five DEV daily compiles took blacksmith-12vcpu-macos-26 from 19:29Z, past 6 vCPU
        # queued at its slot count; at 22:51Z 12 vCPU ran 0 with 20 queued (oldest 202 min) while 6 vCPU ran 17.
        busy = [slot("cmux8s-glaeda-2", busy=True), runner("cmux13s-glaeda-9", SIDE, busy=True)]
        snap = snapshot({SMALL: 3, LARGE: 0, "blacksmith-6vcpu-macos-15": 0})
        snap["pools"][SMALL].update(queued=13, running=17)
        snap["pools"][LARGE].update(queued=0, running=0)
        snap["pools"]["blacksmith-6vcpu-macos-15"].update(queued=11, running=0)
        for candidate in ("", LARGE):
            with self.subTest(candidate=candidate):
                result = self.daily(busy, {}, snap, BLACKSMITH_CANDIDATE=candidate)
                self.assertNotEqual(json.loads(result["runs_on"]), LARGE)
        # A queue on any pool label (here only macos-15) holds 12 vCPU back when 6 vCPU is full.
        only15 = snapshot({SMALL: 5, LARGE: 0, "blacksmith-6vcpu-macos-15": 5})
        only15["pools"][SMALL]["queued"] = 56
        result = self.daily(busy, {}, only15)
        self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (FRESH, "owned"))
        self.assertIn("shared pool", result["reason"])
        # With nothing queued anywhere, 12 vCPU is still the variable's moving pick.
        idle = snapshot({SMALL: 0, LARGE: 0})
        result = self.daily(busy, {}, idle, BLACKSMITH_CANDIDATE=LARGE)
        self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (LARGE, "blacksmith"))

    def test_an_idle_dev_slot_beats_blacksmith_but_an_idle_side_runner_never_places_it(self):
        result = self.daily([slot("cmux8s-glaeda-2"), runner("cmux13s-glaeda-9", SIDE)], {},
                            snapshot({SMALL: 0, LARGE: 0}))
        self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (FRESH, "owned"))
        for snap in (snapshot({SMALL: 0, LARGE: 0}), snapshot({SMALL: 49, LARGE: 30}), None):
            with self.subTest(snapshot=snap):
                result = self.daily([slot("cmux8s-glaeda-2", busy=True), runner("cmux13s-glaeda-9", SIDE)], {}, snap)
                self.assertNotEqual(json.loads(result["runs_on"]) if result["runs_on"] else "", SIDE)
                self.assertNotEqual(result.get("runner_label"), SIDE)

    def test_an_idle_nightly_slot_comes_after_the_nearest_cache_and_before_the_dev_slot_and_blacksmith(self):
        # The runner hook ranks the DEV daily compile nightly-tier, so the nightly slot admits it. Leo: "Nightlies
        # come first on the fleet". Order: owned idle on the nearest cache, idle nightly slot, DEV slot, Blacksmith.
        nightly = "glaeda-nightly-std-xcode-26.6"
        night = runner("cmux20s-glaeda-nightly", nightly)
        # A claimable warm host still wins.
        result = self.daily([slot("cmux8s-glaeda-2"), night], self.records(cmux8s=1), NIGHTLY_LABEL=nightly)
        self.assertEqual((result["runner_label"], result["host"]), (FRESH, "cmux8s"))
        # Without one, the idle nightly slot beats the idle DEV slot label and Blacksmith.
        for runners in ([slot("cmux8s-glaeda-2"), slot("cmux9s-glaeda-2"), night],
                        [slot("cmux8s-glaeda-2", busy=True), runner("cmux13s-glaeda-9", SIDE), night]):
            with self.subTest(runners=[r["name"] for r in runners]):
                result = self.daily(runners, {}, snapshot({SMALL: 0, LARGE: 0}), NIGHTLY_LABEL=nightly)
                self.assertEqual((json.loads(result["runs_on"]), result["runner_label"], result["pool"]),
                                 (nightly, nightly, "owned"))
        # A busy or offline nightly slot is no pick: the DEV slot, then Blacksmith, as before.
        for state in (dict(busy=True), dict(status="offline")):
            with self.subTest(**state):
                busy_night = runner("cmux20s-glaeda-nightly", nightly, **state)
                result = self.daily([slot("cmux8s-glaeda-2"), slot("cmux9s-glaeda-2"), busy_night], {},
                                    NIGHTLY_LABEL=nightly)
                self.assertEqual(json.loads(result["runs_on"]), FRESH)
                result = self.daily([slot("cmux8s-glaeda-2", busy=True), busy_night], {},
                                    snapshot({SMALL: 0, LARGE: 0}), NIGHTLY_LABEL=nightly)
                self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (SMALL, "blacksmith"))
        # Unset, it is never read.
        result = self.daily([slot("cmux8s-glaeda-2"), slot("cmux9s-glaeda-2"), night], {})
        self.assertEqual(json.loads(result["runs_on"]), FRESH)

    def test_an_owned_class_pool_with_room_comes_before_blacksmith(self):
        # 2026-11-27 19:29Z-19:54Z: five DEV daily compiles (runs 46056807213 to 46059643627) placed "no owned runner
        # is idle; Blacksmith macOS overflow: blacksmith-12vcpu-macos-26", which started nothing for 93 minutes, while
        # glaeda-std-xcode-26.6 ran 8 jobs with 1 queued and a p90 wait of 54 s.
        std = SIDE.replace("glaeda-side-", "glaeda-")
        busy_slot = slot("cmux8s-glaeda-2", busy=True)
        pool = [runner("cmux30s-glaeda", std), runner("cmux31s-glaeda", std), runner("cmux32s-glaeda", std, busy=True)]
        moving = snapshot({SMALL: 0, LARGE: 0})
        moving["pools"][SIDE] = {"queued": 1, "running": 8}
        result = self.daily([busy_slot, *pool], {}, moving)
        self.assertEqual((json.loads(result["runs_on"]), result["runner_label"], result["pool"]), (std, std, "owned"))
        self.assertIn("2 idle runners and its family 1 jobs queued", result["reason"])
        # Every idle runner is spoken for by the family's queue (side jobs count: the same Macs): Blacksmith, as before.
        full = snapshot({SMALL: 0, LARGE: 0})
        full["pools"][SIDE] = {"queued": 2, "running": 8}
        result = self.daily([busy_slot, *pool], {}, full)
        self.assertEqual((json.loads(result["runs_on"]), result["pool"]), (SMALL, "blacksmith"))
        # No snapshot, or one past ROOM_SNAPSHOT_MINUTES: the family's queue is unknown, so no room is claimed.
        for snap in (None, snapshot({SMALL: 0, LARGE: 0}, age_minutes=place.ROOM_SNAPSHOT_MINUTES + 5)):
            with self.subTest(snapshot=bool(snap)):
                result = self.daily([busy_slot, *pool], {}, snap)
                self.assertEqual(result["pool"], "blacksmith")
        # Room never outranks the nearest cache, the nightly slot or an idle DEV slot.
        result = self.daily([slot("cmux8s-glaeda-2"), *pool], self.records(cmux8s=1), moving)
        self.assertEqual((result["runner_label"], result["host"]), (FRESH, "cmux8s"))
        result = self.daily([slot("cmux8s-glaeda-2"), *pool], {}, moving)
        self.assertEqual(json.loads(result["runs_on"]), FRESH)
        # An idle side-only runner is still no place (the side queue is handed out oldest first).
        result = self.daily([busy_slot, runner("cmux13s-glaeda-9", SIDE)], {}, moving)
        self.assertEqual(result["pool"], "blacksmith")

    def test_unreadable_runners_or_owned_pools_off_keep_the_route(self):
        def refused():
            raise RuntimeError("HTTP 403")
        self.assertEqual(self.daily(refused, self.records(cmux8s=1))["runs_on"], "")
        self.assertEqual(self.daily([slot("cmux8s-glaeda-2")], {}, SIDE_LABEL="blacksmith-6vcpu-macos-26")["runs_on"], "")


class SharedFirstLook(unittest.TestCase):
    def test_busy_document_is_used_once_then_live_state_places_the_compile(self):
        import pr_runner_pool as pool
        idle = dict(root_runner("synthetic-glaeda-1"), id=1, os="macOS")
        busy = dict(idle, busy=True)
        doc = dict(schema="runner-state/v1", repository="manaflow-ai/cmux", complete=True,
                   generated_at=dt.datetime.now(dt.timezone.utc).isoformat(),
                   repository_runners=[], runner_groups={"glaeda-minis": [busy]}, scale_sets={})
        raw = base64.b64encode(gzip.compress(json.dumps(doc).encode())).decode()
        env = dict(GITHUB_REPOSITORY="manaflow-ai/cmux", ROUTE_TOKEN="synthetic-token", SIDE_LABEL=SIDE,
                   SHA="a" * 40, WAIT_SECONDS="60", POLL_SECONDS="30", CI_RUNNER_STATE=raw)
        paths, clock, output = [], [0.0], io.StringIO()
        def api(path):
            paths.append(path)
            if "visible_to_repository" in path:
                return {"runner_groups": [{"name": "glaeda-minis", "id": 10}]}
            if "/10/runners" in path:
                return {"runners": [idle]}
            return {}
        real_place = place.place
        def execute(env, *args, **kwargs):
            return real_place(env, *args, **kwargs, clock=lambda: clock[0],
                              sleep=lambda seconds: clock.__setitem__(0, clock[0] + seconds))
        with mock.patch.dict(os.environ, env, clear=True), \
             mock.patch.object(pool.GitHub, "get_api", side_effect=api), \
             mock.patch.object(place, "place", side_effect=execute), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(place.main([]), 0)
        self.assertIn(place.static_label(idle["name"]), output.getvalue())
        self.assertEqual(clock[0], 30)
        self.assertEqual(sum("/10/runners" in path for path in paths), 1)
        self.assertEqual(sum(path.startswith("/repos/manaflow-ai/cmux/actions/runners") for path in paths), 1)


class HolderScriptTests(unittest.TestCase):
    def test_the_holder_record_is_written_only_for_a_host_build(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        report, out = Path(temp.name) / "report.txt", Path(temp.name) / "out"
        script = str(ROOT / "scripts/cmux-next/dev-cas-holder.sh")
        env = git_fixture_env.fixture_env({"RUNNER_NAME": "CMUX74-glaeda-2", "GITHUB_SHA": "a" * 40, "PATH": "/usr/bin:/bin"})
        report.write_text("mode=instance\nderived_data=/x\nprevious_sha=\n")
        printed = subprocess.run([script, str(report), str(out)], capture_output=True, text=True, check=True, env=env)
        self.assertEqual((printed.stdout, out.exists()), ("", False))
        report.write_text("mode=host\nderived_data=/x\nprevious_sha=\n")
        printed = subprocess.run([script, str(report), str(out)], capture_output=True, text=True, check=True, env=env)
        self.assertEqual(printed.stdout, "holder=cmux74\n")
        self.assertEqual(json.loads((out / "holder.json").read_text())["host"], "cmux74")


if __name__ == "__main__":
    unittest.main()
