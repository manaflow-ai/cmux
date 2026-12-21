#!/usr/bin/env python3
"""keep-warm does not build the tip a second time while its slot is still inside the warm-serve claim limit.

2026-12-16: each tip build took 9-20 min (cargo: the tip's tree is not published yet) and the tip moved 3, 8, 14
and 16 commits meanwhile. keep-warm built it again after each, so the slot sat busy building and was never usable
(a build is served from a slot at most WARM_SERVE_NEAR_COMMITS = 10 commits from its commit).
Leo, 2026-12-16: "these should all be warm and <1min!".
Run: python3 scripts/cmux-next/test_loop_keep_warm_again.py
"""
import importlib.util
import unittest
from unittest.mock import patch
from pathlib import Path

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location("cmux_next_loop", HERE / "loop.py")
loop = importlib.util.module_from_spec(spec)
spec.loader.exec_module(loop)

IDLE = {"cpu": {"startable": True}}


class BuildAgain(unittest.TestCase):
    def test_a_slot_inside_the_claim_limit_is_left_claimable(self):
        for behind in (3, 8, loop.CLAIM_NEAR_COMMITS):
            self.assertFalse(loop.keep_warm_build_again(behind, IDLE), behind)

    def test_a_slot_past_the_claim_limit_builds_again(self):
        self.assertTrue(loop.keep_warm_build_again(loop.CLAIM_NEAR_COMMITS + 1, IDLE))
        self.assertTrue(loop.keep_warm_build_again(16, IDLE))

    def test_nothing_behind_or_unknown_stops(self):
        self.assertFalse(loop.keep_warm_build_again(0, IDLE))
        self.assertFalse(loop.keep_warm_build_again(None, IDLE))

    def test_swap_pressure_stops(self):
        self.assertFalse(loop.keep_warm_build_again(30, {"cpu": {"startable": True}, "swap": {"pressured": True}}))

    def test_claim_limit_matches_the_serve_queue(self):
        self.assertEqual(loop.CLAIM_NEAR_COMMITS, 10)


class FailureCooldown(unittest.TestCase):
    @staticmethod
    def failure(ts, owner=loop.KEEP_WARM_OWNER, error="live code build failed: exited 1", **fields):
        return {"owner": owner, "ok": False, "error": error, "ts": ts, **fields}

    def test_cooldown_starts_on_third_failure_and_is_bounded(self):
        last = {}
        for i in range(1, 7):
            row = self.failure(10_000 + i * 1800, sha=f"sha-{i}")
            loop.record_keep_warm_failure(row, last)
            count = min(i, 4)
            self.assertEqual(row["keep_warm_failure_count"], count)
            bound = 0 if i < 3 else 1800 if i == 3 else 3600
            self.assertEqual(loop.keep_warm_retry_after(row, row["ts"]), bound)
            self.assertEqual(loop.keep_warm_retry_after(row, row["ts"] + bound), 0)
            if bound:
                self.assertEqual(loop.keep_warm_retry_after(row, row["ts"] + bound - 1), 1)
            last = row

    def test_success_other_error_owner_and_old_streak_reset(self):
        old = self.failure(10_000, keep_warm_failure_count=4)
        for previous in (
            {**old, "ok": True},
            {**old, "ok": None, "stopped": "disk"},
            {**old, "error": "disk admission refused"},
            {**old, "owner": "refresh"},
            {**old, "ts": 10},  # two hours old
            {**old, "ts": 12_000},  # clock went backwards
        ):
            new = self.failure(11_000)
            loop.record_keep_warm_failure(new, previous)
            self.assertEqual(new["keep_warm_failure_count"], 1, previous)
            self.assertEqual(loop.keep_warm_retry_after(new, new["ts"]), 0)

    def test_build_failure_families_and_legacy_row(self):
        for error in ("cargo build exited 101: error", "cargo build of the daemons still running after 3700 s",
                      "Debug build failed: exited 1", "live code build failed: exited 65"):
            old = self.failure(10_000, error=error)
            self.assertEqual(loop.keep_warm_failure_count(old), 1)
            row = self.failure(10_100)
            loop.record_keep_warm_failure(row, old)
            self.assertEqual(row["keep_warm_failure_count"], 2)

    def test_missing_future_or_invalid_timestamp_fails_open(self):
        for ts in (None, float("nan"), float("inf"), 11_000, "10000", True):
            row = self.failure(ts, keep_warm_failure_count=4)
            self.assertEqual(loop.keep_warm_retry_after(row, 10_000), 0)

    def test_only_speculative_refresh_skips_new_tip_in_cooldown(self):
        state = {"slot": "a", "build": "live", "built_sha": "good",
                 "last": self.failure(10_000, sha="bad", keep_warm_failure_count=4)}
        target = {"sha": "new-tip", "how": "tip"}
        with patch.object(loop, "resolve_target", return_value=target), \
             patch.object(loop.time, "time", return_value=10_500), \
             patch.object(loop, "remote_apply", return_value=0) as apply:
            result = loop.refresh_slot({}, state, True, loop.KEEP_WARM_OWNER)
            self.assertEqual(result.get("skipped"), "background build failure cooldown")
            self.assertEqual(result["retry_after_s"], 3100)
            apply.assert_not_called()
            for owner in ("refresh", "prebuild branch"):
                self.assertEqual(loop.refresh_slot({}, state, True, owner)["exit"], 0)
                self.assertEqual(apply.call_args.args[0].owner, owner)

    def test_retry_after_cooldown_and_existing_same_sha_skip(self):
        state = {"slot": "a", "build": "live", "built_sha": "good",
                 "last": self.failure(10_000, sha="bad", keep_warm_failure_count=4)}
        with patch.object(loop, "resolve_target", return_value={"sha": "bad", "how": "tip"}), \
             patch.object(loop.time, "time", return_value=10_500), \
             patch.object(loop, "remote_apply", return_value=0) as apply:
            self.assertEqual(loop.refresh_slot({}, state, True, loop.KEEP_WARM_OWNER)["skipped"],
                             "target failed here")
            apply.assert_not_called()
        with patch.object(loop, "resolve_target", return_value={"sha": "new-tip", "how": "tip"}), \
             patch.object(loop.time, "time", return_value=13_600), \
             patch.object(loop, "remote_apply", return_value=0) as apply:
            self.assertEqual(loop.refresh_slot({}, state, True, loop.KEEP_WARM_OWNER)["exit"], 0)
            self.assertEqual(apply.call_count, 1)


if __name__ == "__main__":
    unittest.main()
