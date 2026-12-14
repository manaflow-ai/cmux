#!/usr/bin/env python3
"""Replay the single-run nightly job graph without a runner, network or sleep."""
from __future__ import annotations

import subprocess
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import nightly_speed as ns


def at(minute):
    return f"2026-12-13T00:{minute:02d}:00Z"


def step(name, start, end, conclusion="success"):
    return {"name": name, "started_at": at(start), "completed_at": at(end),
            "conclusion": conclusion}


def job(name, start, end, host, steps=(), conclusion="success"):
    return {"name": name, "created_at": at(1), "started_at": at(start),
            "completed_at": at(end), "runner_name": host, "steps": list(steps),
            "conclusion": conclusion}


def publish_steps(start, end):
    return [step(ns.FEED_STEP, start, end), step(ns.READBACK_STEP, end, end + 1)]


def record(jobs):
    run = {"id": 12345, "run_attempt": 1, "created_at": at(0), "head_sha": "a" * 40}
    row, why = ns.build_record(run, run, [], jobs, ns.ts(at(0)))
    assert row is not None, why
    return row


class SplitNightlySpeed(unittest.TestCase):
    def phases(self, row, expected):
        self.assertEqual({k: row["stages"].get(k) for k in expected}, expected)
        total = sum(row["stages"].get(k, 0) for k in ns.TOP_STAGES)
        self.assertAlmostEqual(total, row["push_to_feed"])

    def test_off_signer_build_is_build_time_not_pre_build_wait(self):
        row = record([
            job("nightly-next-build", 4, 24, "compile-host", [step(ns.BUILD_STEP, 6, 22)]),
            job("nightly-next-one", 26, 39, "sign-host",
                [step(ns.BUILD_STEP, 27, 27, "skipped"), step(ns.NOTARIZE_STEP, 28, 33),
                 *publish_steps(35, 37)]),
        ])
        self.phases(row, {"b_pre_build": 3, "c_build": 20, "f_pre_sign": 2,
                          "j_one_job": 11, "c1_compile": 16, "g1_notarize": 5})
        self.assertEqual(row["runners"], {"build": "compile-host", "sign": "sign-host",
                                          "publish": "sign-host"})
        self.assertTrue(row["confirmed"])

    def test_split_publication_keeps_signer_and_publisher_distinct(self):
        row = record([
            job("nightly-next-build", 4, 24, "compile-host", [step(ns.BUILD_STEP, 6, 22)]),
            job("nightly-next-one", 26, 33, "sign-host",
                [step("Set up runner", 26, 27), step(ns.NOTARIZE_STEP, 28, 32)]),
            job("nightly-next-one-publish", 35, 41, "publish-host",
                [step("Set up runner", 35, 36), *publish_steps(37, 39)]),
        ])
        self.phases(row, {"b_pre_build": 3, "c_build": 20, "f_pre_sign": 2,
                          "g_sign": 7, "h_verify": 2, "i_publish": 4, "c1_compile": 16,
                          "g1_notarize": 4})
        self.assertNotIn("j_one_job", row["stages"])
        self.assertEqual(row["runners"], {"build": "compile-host", "sign": "sign-host",
                                          "publish": "publish-host"})
        self.assertEqual(row["stages"]["step:Set up runner"], 1)
        self.assertEqual(row["stages"]["step:publish / Set up runner"], 1)

    def test_builder_step_timings_are_separate_from_signer_and_publisher(self):
        row = record([
            job("nightly-next-build", 4, 24, "compile-host",
                [step("Set up runner", 4, 6), step(ns.BUILD_STEP, 6, 16),
                 step("Upload the prebuilt app", 17, 21),
                 step("Upload the prebuilt app (retry)", 21, 21, "skipped")]),
            job("nightly-next-one", 26, 33, "sign-host",
                [step("Set up runner", 26, 27), step(ns.NOTARIZE_STEP, 28, 32)]),
            job("nightly-next-one-publish", 35, 41, "publish-host",
                [step("Set up runner", 35, 36), *publish_steps(37, 39)]),
        ])
        self.phases(row, {"b_pre_build": 3, "c_build": 20, "f_pre_sign": 2,
                          "g_sign": 7, "h_verify": 2, "i_publish": 4,
                          "c1_compile": 10, "g1_notarize": 4})
        stages = row["stages"]
        self.assertEqual(stages["step:build / Set up runner"], 2)
        self.assertEqual(stages["step:Set up runner"], 1)
        self.assertEqual(stages["step:publish / Set up runner"], 1)
        self.assertEqual(stages["step:build / Upload the prebuilt app"], 4)
        self.assertNotIn("step:build / Upload the prebuilt app (retry)", stages)
        self.assertNotIn("step:build / " + ns.BUILD_STEP, stages)

    def test_failed_builder_step_remains_visible_on_signer_fallback(self):
        row = record([
            job("nightly-next-build", 4, 14, "compile-host",
                [step("Upload the prebuilt app", 6, 12, "failure")], conclusion="failure"),
            job("nightly-next-one", 16, 39, "sign-host",
                [step(ns.BUILD_STEP, 17, 27), *publish_steps(35, 37)]),
        ])
        self.assertEqual(row["stages"]["step:build / Upload the prebuilt app"], 6)
        self.assertEqual(row["stages"]["c1_compile"], 10)
        self.assertEqual(row["runners"]["build"], "sign-host")

    def test_skipped_external_job_preserves_single_job_timing(self):
        row = record([
            job("nightly-next-build", 4, 4, "unused", conclusion="skipped"),
            job("nightly-next-one", 5, 29, "one-host",
                [step(ns.BUILD_STEP, 7, 17), step(ns.NOTARIZE_STEP, 18, 24),
                 *publish_steps(25, 27)]),
        ])
        self.phases(row, {"b_pre_build": 4, "j_one_job": 22,
                          "c1_compile": 10, "g1_notarize": 6})
        self.assertNotIn("c_build", row["stages"])
        self.assertEqual(row["runners"], {"build": "one-host", "publish": "one-host"})

    def test_failed_external_build_and_signer_fallback(self):
        row = record([
            job("nightly-next-build", 4, 14, "compile-host",
                [step(ns.BUILD_STEP, 6, 12, "failure")], conclusion="failure"),
            job("nightly-next-one", 16, 39, "sign-host",
                [step(ns.BUILD_STEP, 17, 27), *publish_steps(35, 37)]),
        ])
        self.phases(row, {"b_pre_build": 3, "c_build": 10, "f_pre_sign": 2,
                          "j_one_job": 21, "c1_compile": 10})
        self.assertEqual(row["runners"]["build"], "sign-host")
        self.assertEqual(row["stages"]["job:nightly-next-build"], 10)

    def test_publisher_without_signer_receipt_does_not_claim_to_compile(self):
        row = record([
            job("nightly-next-one-publish", 35, 41, "publish-host", publish_steps(37, 39)),
        ])
        self.assertEqual(row["runners"], {"publish": "publish-host"})
        self.assertEqual(row["stages"]["i_publish"], 4)
        for key in ("b_pre_build", "c_build", "g_sign", "c1_compile", "j_one_job"):
            self.assertNotIn(key, row["stages"])


class LegacyCompileHistory(unittest.TestCase):
    @staticmethod
    def sample(n, stages):
        return {"build": str(n), "merge_to_feed": 45, "stages": stages}

    def legacy(self, n):
        return self.sample(n, {"j_one_job": 20, "job:nightly-next-build": 15,
                               "c1_compile": 0, "promote": 0})

    def test_legacy_skipped_compile_does_not_invent_zero_baseline(self):
        history = [self.legacy(n) for n in range(8)]
        history += [self.sample(n, {"c_build": 14, "c1_compile": 5.6, "promote": 2})
                    for n in range(8, 12)]
        result = ns.check(history, ".", pr_data={})
        self.assertNotIn("c1_compile", result["slow"])
        self.assertNotIn("c1_compile", result["rows"][0]["stages"])
        self.assertEqual(history[0]["stages"]["c1_compile"], 0)
        self.assertEqual(result["p95"], 45)
        self.assertEqual(ns.trailing_medians(history, 8)["promote"], 0)
        self.assertIsNone(next(s for s in result["diff"]["stages"]
                               if s["stage"] == "c1_compile")["ref"])

    def test_current_samples_still_detect_real_compile_regressions(self):
        history = [self.sample(n, {"c_build": 6, "c1_compile": 2}) for n in range(5)]
        history += [self.legacy(5)]
        history += [self.sample(n, {"c_build": 10, "c1_compile": 6}) for n in range(6, 9)]
        result = ns.check(history, ".", pr_data={})
        self.assertIn("c1_compile", result["slow"])
        bisect = next(b for b in result["bisect"] if b["stage"] == "c1_compile")
        self.assertEqual(bisect["first_slow"]["build"], "6")
        self.assertIsNone(bisect["last_ok"])
        self.assertIsNone(bisect["pipeline_commits"])

    def test_current_and_genuine_one_job_zero_are_preserved(self):
        current = self.sample(1, {"c_build": 1, "c1_compile": 0,
                                  "j_one_job": 12, "job:nightly-next-build": 1})
        one = self.sample(2, {"j_one_job": 12, "c1_compile": 0})
        for row in (current, one):
            self.assertEqual(ns.comparable_stages(row)["c1_compile"], 0)


class VerifiedFeedEvidence(unittest.TestCase):
    def setUp(self):
        self.entry = {"build": "1234501", "sha": "a" * 40, "sign_run": 12345,
                      "feed_at": ns.iso(ns.time.time() - 60), "confirmed": True,
                      "confirmed_identity": False, "sha_source": "run_head"}
        self.verified = dict(self.entry, sha="b" * 40, confirmed_identity=True,
                             sha_source="signed_notes")
        self.issue = {"number": 9, "body": ns.history_comment([], [], feeds=[self.entry])}
        self.state = {"records": [], "unpublished": [], "new": [], "new_unpublished": [],
                      "feeds": [self.verified], "pr_attribution": {}}
        self.writes = []

    def write(self):
        def gh(cmd, **kwargs):
            self.assertEqual(cmd[:4], ["gh", "issue", "edit", "9"])
            self.writes.append(kwargs["input"])
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with patch.object(ns, "find_issue", return_value=self.issue):
            return ns.write_issue(self.state, "o/hq", "t", ".", run=gh)

    def test_identity_only_progress_is_written_once(self):
        self.assertEqual(self.write(), "#9")
        self.assertEqual(ns.parse_history(self.writes[0])["feeds"], [self.verified])
        self.issue["body"] = self.writes[0]
        self.assertIn("nothing new", self.write())
        self.assertEqual(len(self.writes), 1)

    def test_unverified_receipt_does_not_trigger_write(self):
        self.state["feeds"] = [dict(self.verified, build="1234601", confirmed=False)]
        self.assertIn("nothing new", self.write())
        self.assertEqual(self.writes, [])

    def test_receipt_without_identity_does_not_trigger_write(self):
        self.state["feeds"] = [dict(self.entry, build="1234601")]
        self.assertIn("nothing new", self.write())
        self.assertEqual(self.writes, [])

    def test_normal_new_run_still_triggers_write(self):
        self.state.update(new=["1234501"], feeds=[self.entry])
        self.assertEqual(self.write(), "#9")
        self.assertEqual(len(self.writes), 1)


if __name__ == "__main__":
    unittest.main()
