#!/usr/bin/env python3
"""Replay the single-run nightly job graph without a runner, network or sleep."""
from __future__ import annotations

import json
import subprocess
import sys
import threading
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


def _no_git(cmd, **kw):
    return subprocess.CompletedProcess(cmd, 128, "", "")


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

    def test_recovery_observations_survive_job_history_trimming(self):
        jobs = [job("nightly-next-one", 2, 10, "sign-host", [
            step("Authenticate the notarized Nightly checkpoint", 3, 4),
            step("Join the Chromium fetch on checkpoint recovery", 4, 5),
            step("Codesign apps", 5, 5, "skipped"),
            step(ns.NOTARIZE_STEP, 5, 5, "skipped")]),
            job("nightly-next-one-publish", 11, 15, "publish-host", publish_steps(12, 13))]
        run = {"id": 12345, "run_attempt": 2, "created_at": at(0), "head_sha": "a" * 40}
        row, why = ns.build_record(run, run, [], jobs, ns.ts(at(0)))
        self.assertIsNone(why)
        saved = json.loads(ns.history_doc([row], [], jobs_keep=0))["records"][0]
        self.assertNotIn("jobs", saved)
        self.assertEqual(saved["sign_attempt"], 2)
        self.assertEqual(saved["checkpoint_steps"], {"authenticate": "success", "restore_join": "success",
                                                     "sign": "skipped", "notarize": "skipped"})

    def test_successful_auth_step_can_still_fall_back_to_signing(self):
        row = record([job("nightly-next-one", 2, 14, "sign-host", [
            step("Authenticate the notarized Nightly checkpoint", 3, 4),
            step("Join the Chromium fetch on checkpoint recovery", 4, 4, "skipped"),
            step("Codesign apps", 4, 6), step(ns.NOTARIZE_STEP, 6, 9), *publish_steps(10, 11)])])
        self.assertEqual(row["checkpoint_steps"]["restore_join"], "skipped")
        self.assertEqual(row["checkpoint_steps"]["notarize"], "success")
        self.assertEqual(row["stages"]["g1_notarize"], 3)

    def test_only_skipped_or_absent_checkpoint_steps_add_no_history(self):
        row = record([job("nightly-next-one", 2, 14, "sign-host", [
            step("Download the encrypted Nightly checkpoint", 3, 3, "skipped"),
            step(ns.NOTARIZE_STEP, 6, 9), *publish_steps(10, 11)])])
        self.assertNotIn("checkpoint_steps", row)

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

    def test_queue_waits_keep_job_identity_and_exclude_post_feed_jobs(self):
        row = record([
            job("resolve-nightly-cmux-tui-client", 16, 18, "linux-a"),
            job("nightly webview checks before the signer", 15, 19, "linux-b"),
            job("nightly-next-build", 20, 25, "compile-host"),
            job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
            job("late attestation", 40, 42, "linux-a"),
            job("skipped control", 4, 4, "unused", conclusion="skipped"),
            dict(job("unknown creation", 10, 11, "linux-a"), created_at=None),
            dict(job("reversed creation", 10, 11, "linux-a"), created_at=at(12)),
        ])
        stages = row["stages"]
        self.assertEqual(stages["queue:resolve-nightly-cmux-tui-client"], 15)
        self.assertEqual(stages["queue:nightly webview checks before the signer"], 14)
        self.assertEqual(stages["queue:nightly-next-build"], 19)
        for name in ("late attestation", "skipped control", "unknown creation", "reversed creation"):
            self.assertNotIn("queue:" + name, stages)
        self.phases(row, {"b_pre_build": 19, "c_build": 5, "f_pre_sign": 1, "j_one_job": 11})

    def test_runner_hook_is_visible_even_with_immediate_assignment(self):
        row = record([
            job("decide", 1, 14, "mac-a", [step(ns.HOOK_STEP, 2, 12)]),
            job("decide", 2, 6, "mac-b", [step(ns.HOOK_STEP, 2, 5)]),
            job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
        ])
        self.assertEqual(row["stages"]["queue:decide"], 0)
        self.assertEqual(row["merge_to_feed"], 37)
        result = ns.check([row], ".", run=_no_git, pr_data={})
        self.assertEqual(result["hook_waits"], [("decide", 10), ("decide #2", 3)])
        self.assertIn("Runner setup before feed upload", ns.render_verdict(result))
        self.assertIn("`decide` 10.0 min", ns.render_verdict(result))
        self.assertNotIn("hook:decide", result["slow"])

    def test_runner_hook_requires_a_real_interval_inside_the_job_before_feed(self):
        row = record([
            job("skipped", 1, 10, "mac-a", [step(ns.HOOK_STEP, 2, 7, "skipped")]),
            job("unknown", 1, 10, "mac-a", [dict(step(ns.HOOK_STEP, 2, 7), completed_at=None)]),
            job("reversed", 1, 10, "mac-a", [step(ns.HOOK_STEP, 7, 2)]),
            job("early", 3, 10, "mac-a", [step(ns.HOOK_STEP, 2, 7)]),
            job("overrun", 1, 6, "mac-a", [step(ns.HOOK_STEP, 2, 7)]),
            job("late", 31, 42, "mac-a", [step(ns.HOOK_STEP, 32, 40)]),
            job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
        ])
        self.assertFalse(any(k.startswith("hook:") for k in row["stages"]))
        self.assertNotIn("Runner setup before feed upload", ns.render_verdict(ns.check([row], ".", run=_no_git, pr_data={})))

    def test_runner_hook_regression_is_distinct_from_queue_and_job_wall(self):
        history = [record([
            job("decide", 1, 14, "mac-a", [step(ns.HOOK_STEP, 2, end)]),
            job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
        ]) for end in (3, 3, 3, 3, 3, 12)]
        self.assertEqual(ns.judge(history)[-1]["slow"], {"hook:decide": [10, 1]})

    def test_queue_regression_is_visible_when_execution_wall_is_unchanged(self):
        history = []
        for n in range(6):
            row = record([
                job("resolve-nightly-cmux-tui-client", 2 if n < 5 else 16,
                    3 if n < 5 else 17, "linux-a"),
                job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
            ])
            history.append(row)
        verdict = ns.judge(history)[-1]
        self.assertEqual(verdict["slow"]["queue:resolve-nightly-cmux-tui-client"], [15, 1])
        self.assertNotIn("job:resolve-nightly-cmux-tui-client", verdict["slow"])

    def test_first_queue_observation_is_visible_without_comparable_history(self):
        history = []
        for n in range(5):
            row = record([
                job("resolve-nightly-cmux-tui-client", 2, 3, "linux-a"),
                job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
            ])
            row["build"] = str(n)
            row["stages"] = {k: v for k, v in row["stages"].items()
                             if not k.startswith("queue:")}
            history.append(row)
        row = record([
            job("resolve-nightly-cmux-tui-client", 16, 17, "linux-a"),
            job("nightly-next-one", 26, 39, "sign-host", publish_steps(35, 37)),
            job("late attestation", 40, 42, "linux-a"),
            dict(job("unknown creation", 10, 11, "linux-a"), created_at=None),
        ])
        history.append(row)
        result = ns.check(history, ".", run=_no_git, pr_data={})
        self.assertNotIn("queue:resolve-nightly-cmux-tui-client", result["slow"])
        self.assertIn(("resolve-nightly-cmux-tui-client", 15), result["queue_waits"])
        visible = ns.render_verdict(result).split("Longest observed pre-feed job queue waits", 1)[1].splitlines()[0]
        self.assertIn("`resolve-nightly-cmux-tui-client` 15.0 min", visible)
        self.assertNotIn("late attestation", visible)
        self.assertNotIn("unknown creation", visible)
        self.assertIn("not additive", visible)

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
        result = ns.check(history, ".", run=_no_git, pr_data={})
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
        result = ns.check(history, ".", run=_no_git, pr_data={})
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


class EarlierAttemptBackfill(unittest.TestCase):
    def setUp(self):
        self.sign = {"id": 12345, "run_attempt": 5, "status": "completed",
                     "conclusion": "failure", "display_title": "Nightly",
                     "created_at": at(0), "run_started_at": at(4),
                     "head_sha": "a" * 40}
        self.issue = {"number": 9, "body": ns.history_comment([], [],
                      classified={"from": at(0), "to": at(4)})}
        self.runs = [self.sign]
        self.reads = []
        self.read_pairs = []
        self.fail_attempt = None
        self.fail_run = None
        self.writes = []
        self.now = ns.ts(at(50))

    def poll(self):
        def api(path, *_):
            if "/workflows/" in path:
                return {"workflow_runs": self.runs}
            run_id = int(path.split("/runs/", 1)[1].split("/", 1)[0])
            attempt = int(path.split("/attempts/")[1].split("/")[0])
            self.reads.append(attempt)
            self.read_pairs.append((run_id, attempt))
            if attempt == self.fail_attempt and (self.fail_run is None or self.fail_run == run_id):
                raise ns.SourceError("transient fixture failure")
            jobs = [job("nightly-next-one", 6, 9, "host", publish_steps(7, 8))] if attempt == 1 else []
            return {"jobs": jobs}

        def gh(cmd, **kwargs):
            self.assertEqual(cmd[:4], ["gh", "issue", "edit", "9"])
            self.writes.append(kwargs["input"])
            self.issue["body"] = kwargs["input"]
            return subprocess.CompletedProcess(cmd, 0, "", "")

        with patch.object(ns, "find_issue", return_value=self.issue), \
                patch.object(ns, "gh_api", side_effect=api), \
                patch.object(ns, "landing_times", return_value={}), \
                patch.object(ns, "provider_pr_merges", return_value={}), \
                patch.object(ns, "pr_attribution", return_value={}), \
                patch.object(ns.time, "time", return_value=self.now):
            state = ns.record("o/r", "o/hq", 8, ".", "base", "t", "h")
            ns.write_issue(state, "o/hq", "h", ".", run=gh)
        return state

    def test_backfill_continues_across_quiet_polls_and_transient_failure(self):
        self.fail_attempt = 3
        first = self.poll()
        self.assertEqual(self.reads, [5, 4, 3])
        self.assertEqual(first["classified"]["to"], at(4))
        self.assertEqual(ns.parse_history(self.issue["body"])["classified"]["examined"], [[12345, 4]])
        self.assertNotIn("complete", first["classified"])

        self.fail_attempt = None
        self.reads.clear()
        second = self.poll()
        self.assertEqual(self.reads, [3, 2], "do not reread the newest or already-examined attempts")
        self.assertEqual(second["new_unpublished"], [])
        self.assertEqual(second["classified"]["to"], at(4))
        self.assertEqual(ns.parse_history(self.issue["body"])["classified"]["examined"],
                         [[12345, 2], [12345, 3], [12345, 4]])

        self.reads.clear()
        third = self.poll()
        self.assertEqual(self.reads, [1])
        self.assertEqual(third["classified"]["complete"], [[12345, 5]])
        self.assertEqual(third["classified"]["to"], at(50))
        saved = ns.parse_history(self.issue["body"])
        self.assertEqual(saved["classified"]["complete"], [[12345, 5]])
        self.assertEqual([(e["build"], e["confirmed"]) for e in saved["feeds"]], [("1234501", True)])

        self.reads.clear()
        self.poll()
        self.assertEqual(self.reads, [])
        self.assertEqual(len(self.writes), 3, "no write when the evidence is unchanged")

    def test_unread_attempt_never_counts_as_examined(self):
        self.fail_attempt = 4
        first = self.poll()
        self.assertEqual(first["classified"]["to"], at(4))
        self.assertNotIn("examined", first["classified"])
        self.assertNotIn("complete", first["classified"])
        self.reads.clear()
        self.poll()
        self.assertEqual(self.reads, [4])
        self.assertEqual(len(self.writes), 1)

    def test_unreadable_oldest_rerun_yields_the_next_backfill_turn(self):
        oldest = dict(self.sign, run_attempt=2)
        newer = dict(oldest, id=12346, created_at=at(1), run_started_at=at(10))
        self.runs = [newer, oldest]
        self.issue["body"] = ns.history_comment([], [ns.unpublished_line(r) for r in self.runs],
                                               classified={"from": at(0), "to": at(4)})
        self.fail_attempt = 1
        self.fail_run = oldest["id"]

        first = self.poll()
        self.assertEqual(self.read_pairs, [(12345, 1)])
        self.assertEqual(first["classified"]["to"], at(4))
        self.assertNotIn("complete", first["classified"])

        self.read_pairs.clear()
        second = self.poll()
        self.assertEqual(self.read_pairs, [(12346, 1)])
        self.assertEqual(second["classified"]["complete"], [[12346, 2]])
        self.assertEqual(second["classified"]["to"], at(4))
        saved = ns.parse_history(self.issue["body"])
        self.assertEqual([(e["build"], e["confirmed"]) for e in saved["feeds"]], [("1234601", True)])

        self.read_pairs.clear()
        self.poll()
        self.assertEqual(self.read_pairs, [(12345, 1)])
        self.assertEqual(len(self.writes), 2, "a lone repeat failure has no progress to save")


class ParallelNotes(unittest.TestCase):
    def test_parallel_notes_overlap_and_preserve_selection(self):
        feeds = [{"build": str(i), "sha": "a" * 40, "confirmed_identity": i == 4} for i in range(6)]
        expected = {"5": "b" * 40, "3": None, "2": "c" * 40, "1": None}
        calls = []
        lock = threading.Lock()
        barrier = threading.Barrier(2, timeout=5)

        def notes(build):
            with lock:
                calls.append(build)
            barrier.wait()
            return expected[build]

        actual = ns.identify(feeds, notes, limit=4, workers=2)
        self.assertCountEqual(calls, expected.keys())
        self.assertEqual(actual, ns.identify(feeds, expected.__getitem__, limit=4))
        self.assertEqual(actual[0], feeds[0])
        self.assertEqual(actual[4], feeds[4])
        self.assertEqual(actual[3], feeds[3])
        self.assertEqual(actual[5]["sha_source"], "signed_notes")
        self.assertFalse(feeds[5]["confirmed_identity"])

    def test_no_work_and_single_item(self):
        feeds = [{"build": "1", "sha": "a" * 40, "confirmed_identity": True}]

        def unexpected(build):
            self.fail(build)

        self.assertEqual(ns.identify(feeds, unexpected, workers=4), feeds)
        self.assertEqual(ns.identify([], unexpected, workers=4), [])
        one = [{"build": "2", "sha": "a" * 40}]
        self.assertEqual(ns.identify(one, lambda _: None, workers=4), one)


class AttributionAncestryCache(unittest.TestCase):
    def test_candidate_membership_equals_full_history(self):
        ancestors = [f"{n:040x}" for n in range(1000)]
        candidates = {ancestors[0], ancestors[-1], "f" * 40}
        with patch.object(ns.subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 0, "\n".join(ancestors), "")
            full = ns._ancestors_since(".", "head", 0, run)
            retained = ns._ancestors_since(".", "head", 0, run, candidates=candidates)
            self.assertEqual(retained, full & candidates)
            self.assertEqual(len(retained), 2)
            self.assertEqual(ns._ancestors_since(".", "head", 0, run, candidates=set()), set())
            self.assertEqual(run.call_args.args[0], ["git", "-C", ".", "rev-list", "head"])

    def test_candidate_filter_does_not_hide_unavailable_ancestry(self):
        with patch.object(ns.subprocess, "run") as run:
            run.return_value = subprocess.CompletedProcess([], 128, "", "missing object")
            self.assertIsNone(ns._ancestors_since(".", "head", 0, run, candidates={"a" * 40}))
            run.side_effect = subprocess.TimeoutExpired(["git", "rev-list"], 120)
            self.assertIsNone(ns._ancestors_since(".", "head", 0, run, candidates={"a" * 40}))


if __name__ == "__main__":
    unittest.main()
