#!/usr/bin/env python3
"""Replay the single-run nightly job graph without a runner, network or sleep."""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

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


if __name__ == "__main__":
    unittest.main()
