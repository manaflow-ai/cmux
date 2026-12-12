#!/usr/bin/env python3
"""Land, then batch (cmuxterm-hq RFD 0281, RFD 0217 part 7): post_merge_batch's land-batch decision and the open-revert
pass, both shadow by default (vars.NEXT_POST_MERGE_LAND_BATCH, vars.POST_MERGE_REVERT_LAND).

Run: python3 tests/test_ci_post_merge_land_batch.py
"""
from __future__ import annotations

import io
import sys
import unittest
from argparse import Namespace
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import post_merge_batch as pmb  # noqa: E402

NOW = datetime(2026, 11, 21, 12, 0, tzinfo=timezone.utc)


def ago(minutes: int) -> str:
    """A created_at this many minutes before the real clock (cmd_tick reads datetime.now)."""
    return (datetime.now(timezone.utc) - timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")


def run(run_id: int, sha: str, created: str, *, status: str = "completed", title: str = "batch tick") -> dict:
    return {"id": run_id, "head_sha": sha, "created_at": created, "status": status, "display_title": title}


class LandBatchTest(unittest.TestCase):
    """Land, then batch (cmuxterm-hq RFD 0217 part 7): at most 8 landings or 10 min after the newest batch run
    started, batch runs overlapping up to three."""

    def test_mode_defaults_to_shadow(self) -> None:
        self.assertEqual(pmb.land_batch_mode(""), "shadow")
        self.assertEqual(pmb.land_batch_mode("bogus"), "shadow")
        self.assertEqual(pmb.land_batch_mode(" ON "), "on")
        self.assertEqual(pmb.land_batch_mode("off"), "off")

    def test_eight_landings_start_a_batch_beside_a_live_one(self) -> None:
        # The old rule skips while any batch runs; this one starts the next, measured from when the newest started.
        runs = [run(2, "b" * 40, "2026-11-21T11:58:00Z", status="in_progress"), run(1, "c" * 40, "2026-11-21T09:00:00Z")]
        self.assertEqual(pmb.tick_decision("a" * 40, runs, NOW, 240, every_merges=8, ahead=lambda base: 8)[0], "skip")
        action, reason = pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: 8)
        self.assertEqual(action, "dispatch", reason)
        self.assertEqual(pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: 7)[0], "skip")

    def test_ten_minutes_start_a_batch_for_one_landing(self) -> None:
        runs = [run(1, "b" * 40, "2026-11-21T11:50:00Z", status="in_progress")]
        self.assertEqual(pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: 1)[0], "dispatch")
        runs = [run(1, "b" * 40, "2026-11-21T11:51:00Z", status="in_progress")]
        self.assertEqual(pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: 1)[0], "skip")
        # An unknown count leaves the clock in charge.
        self.assertEqual(pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: None)[0], "skip")

    def test_at_most_three_live(self) -> None:
        runs = [run(i, f"{i}" * 40, "2026-11-21T11:00:00Z", status="in_progress") for i in (5, 4, 3)]
        action, reason = pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: 50)
        self.assertEqual(action, "skip")
        self.assertIn("3 batch runs live", reason)
        # The judge's own run (self_run_id) is finishing, not live.
        self.assertEqual(pmb.land_batch_decision("a" * 40, runs, NOW, ahead=lambda base: 50, self_run_id=5)[0], "dispatch")

    def test_a_tested_tip_and_a_tip_with_no_verdict(self) -> None:
        def never(base):
            raise AssertionError("no compare call needed")

        live = [run(1, "a" * 40, "2026-11-21T11:00:00Z", status="in_progress")]
        self.assertEqual(pmb.land_batch_decision("a" * 40, live, NOW, ahead=never)[0], "skip")
        done = [run(1, "a" * 40, "2026-11-21T11:00:00Z")]
        self.assertEqual(pmb.land_batch_decision("a" * 40, done, NOW, ahead=never)[0], "skip")
        self.assertEqual(pmb.land_batch_decision("a" * 40, done, NOW, judged=lambda rid: False, ahead=never)[0], "dispatch")
        self.assertEqual(pmb.land_batch_decision("a" * 40, [], NOW, ahead=never)[0], "dispatch")

    def test_the_tick_prints_a_shadow_row_and_the_old_rule_decides(self) -> None:
        live = run(2, "b" * 40, ago(2), status="in_progress")
        older = run(1, "c" * 40, ago(200))
        dispatched = []

        def api(path, method="GET", fields=None, **_):
            if path.endswith("/commits/feat-cmux-next"):
                return {"sha": "a" * 40}
            if "/compare/" in path:
                return {"ahead_by": 9}
            if path.endswith("/dispatches"):
                dispatched.append((path, fields))
                return {}
            if "/actions/runs/" in path and path.endswith("/jobs?per_page=100"):
                return {"jobs": [{"name": "judge", "status": "in_progress"}]}
            if "/actions/workflows/" in path and "/runs?" in path:
                return {"workflow_runs": [live, older]}
            return {}

        for mode, want in (("shadow", []), ("on", ["cmux-next-post-merge.yml"])):
            dispatched.clear()
            args = Namespace(repo="manaflow-ai/cmux", branch="feat-cmux-next", window_minutes="240", every_merges="100",
                             self_run_id=0, stall_minutes="0", land_batch=mode, dry_run=False)
            out = io.StringIO()
            with mock.patch.object(pmb, "gh_api", api), mock.patch.object(pmb, "hourly_kick", lambda *a, **k: "skip"), \
                    mock.patch.object(pmb, "list_runs", lambda *a, **k: [live, older]), \
                    mock.patch.object(pmb, "run_jobs", lambda *a, **k: [{"name": "judge", "status": "in_progress"}]), \
                    mock.patch("sys.stdout", out):
                self.assertEqual(pmb.tick(args), 0)
            text = out.getvalue()
            self.assertIn(f"::notice title=land-batch {mode}::", text)
            row = pmb.json.loads(text.split(f"land-batch {mode}::", 1)[1].splitlines()[0])
            self.assertEqual((row["would"], row["mode"], row["tip"]), ("dispatch", mode, "a" * 40))
            self.assertEqual(row["decided"], "skip" if mode == "shadow" else "dispatch")
            self.assertEqual([p.rsplit("/", 2)[-2] for p, _ in dispatched], want)


class RevertLandTest(unittest.TestCase):
    """RFD 0281: a batch revert quotes its failing check, and each tick says what the revert path does next."""

    def test_the_excerpt_ends_at_the_first_error(self) -> None:
        log = "\n".join([f"2026-12-08T10:00:0{i}.1234567Z line {i}" for i in range(5)]
                        + ["2026-12-08T10:00:06.0Z ##[error]boom: x.rs:3", "2026-12-08T10:00:07.0Z ##[error]Process completed with exit code 1"])
        self.assertEqual(pmb.failing_excerpt(log, lines=3), "line 3\nline 4\n##[error]boom: x.rs:3")
        self.assertEqual(pmb.failing_excerpt("a\nb\nc", lines=2), "b\nc")
        self.assertEqual(pmb.failing_excerpt(None), "")

    def test_the_quote_reads_the_red_job_of_the_origin_run(self) -> None:
        jobs = [{"id": 1, "name": "web / Web tests (2/4)", "conclusion": "success"},
                {"id": 2, "name": "rust / clippy", "conclusion": "failure"}]
        logs = []

        def log_of(repo, job_id):
            logs.append(job_id)
            return "warning: x\n##[error]error[E0308]: mismatched types"

        with mock.patch.object(pmb, "run_jobs", lambda repo, run_id, api=None: jobs):
            quoted = pmb.quote_failing_check("o/r", "77", "rust / clippy", log_of=log_of)
            self.assertEqual(logs, [2])
            self.assertIn("```\nwarning: x\n##[error]error[E0308]: mismatched types\n```", quoted[0])
            self.assertEqual(pmb.quote_failing_check("o/r", "77", "no such job", log_of=log_of), [])
        with mock.patch.object(pmb, "run_jobs", mock.Mock(side_effect=RuntimeError("HTTP 502"))):
            self.assertEqual(pmb.quote_failing_check("o/r", "77", "rust / clippy", log_of=log_of), [])
        self.assertEqual(pmb.quote_failing_check("o/r", "", "rust / clippy", log_of=log_of), [])

    def pr(self, number, minutes, *, labels=(), held=False, title='Revert "x (#5)" (post-merge batch: j red on b)',
           login="cmux-bot[bot]") -> dict:
        body = ("HOLD: someone's merge.\n\n" if held else "") + "Reverts #5 (`abc`): the post-merge batch ..."
        created = (NOW - timedelta(minutes=minutes)).strftime("%Y-%m-%dT%H:%M:%SZ")
        return {"number": number, "title": title, "user": {"login": login}, "body": body, "created_at": created,
                "labels": [{"name": n} for n in labels]}

    def test_followups(self) -> None:
        rows = pmb.revert_followups([
            self.pr(1, 5),                                   # new, unlabelled: label and ping
            self.pr(2, 400, labels=[pmb.LAND_LABEL]),        # labelled and old: nothing
            self.pr(3, 400),                                 # lost its label: label again
            self.pr(4, 10, held=True),                       # a teammate's hold, young: ping only
            self.pr(5, 31, held=True),                       # the hold is past 30 min: label
            self.pr(6, 5, title="Revert something else"),    # not a batch revert
            self.pr(7, 5, login="someone"),                  # not a bot's
        ], NOW)
        self.assertEqual([(r["pr"], r["acts"]) for r in rows],
                         [(1, ["label", "ping"]), (3, ["label"]), (4, ["ping"]), (5, ["label"])])
        self.assertEqual(rows[0]["culprit"], 5)

    def test_the_pass_labels_only_when_on_and_never_stops_the_tick(self) -> None:
        prs = [self.pr(3, 400)]
        for mode, labelled in (("shadow", 0), ("on", 1), ("off", 0)):
            calls = []

            def api(path, method="GET", fields=None, **_):
                calls.append((method, path))
                return prs if "/pulls?" in path else {}

            args = Namespace(repo="o/r", branch="feat-cmux-next", revert_land=mode, dry_run=False)
            out = io.StringIO()
            with mock.patch.object(pmb, "gh_api", api), mock.patch("sys.stdout", out):
                pmb.revert_land_pass(args, NOW, api=api)
            self.assertEqual(sum(1 for m, p in calls if m == "POST" and p.endswith("/issues/3/labels")), labelled, mode)
            self.assertEqual(f"revert-land {mode}" in out.getvalue(), mode != "off")

        def broken(path, **_):
            raise AssertionError("a test api that refuses this path")

        with mock.patch("sys.stdout", io.StringIO()):
            self.assertEqual(pmb.revert_land_pass(Namespace(repo="o/r", branch="b", revert_land="shadow", dry_run=False), NOW, api=broken), [])




if __name__ == "__main__":
    unittest.main()
