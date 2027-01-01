"""The continuous main full-suite run: skip logic, suite choice, issue sync, wiring."""

import importlib.util
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import textwrap
import unittest
from argparse import Namespace
from datetime import datetime, timezone
from unittest.mock import patch

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/main_full_suite.py"
WORKFLOW = ROOT / ".github/workflows/ci-main-full-suite.yml"
SPEC = importlib.util.spec_from_file_location("main_full_suite", SCRIPT)
MODULE = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
SPEC.loader.exec_module(MODULE)

HEAD = "a" * 40
OTHER = "b" * 40


def run(**overrides):
    base = {
        "id": 1,
        "event": "workflow_dispatch",
        "head_branch": "main",
        "path": ".github/workflows/ci.yml",
        "head_sha": HEAD,
        "status": "completed",
        "conclusion": "success",
        "created_at": "2026-09-22T00:00:00Z",
    }
    base.update(overrides)
    return base


class DispatchDecisionTests(unittest.TestCase):
    def test_untested_head_dispatches(self):
        self.assertTrue(MODULE.dispatch_decision([], HEAD)[0])
        self.assertTrue(MODULE.dispatch_decision([run(head_sha=OTHER)], HEAD)[0])

    def test_green_or_red_run_at_head_skips(self):
        for conclusion in ("success", "failure"):
            with self.subTest(conclusion=conclusion):
                self.assertFalse(MODULE.dispatch_decision([run(conclusion=conclusion)], HEAD)[0])

    def test_cancelled_or_errored_run_does_not_count(self):
        for conclusion in ("cancelled", "startup_failure", "skipped", None):
            with self.subTest(conclusion=conclusion):
                self.assertTrue(MODULE.dispatch_decision([run(conclusion=conclusion)], HEAD)[0])

    def test_queued_or_running_run_at_head_skips(self):
        for status in ("queued", "in_progress", "waiting", "pending"):
            with self.subTest(status=status):
                self.assertFalse(
                    MODULE.dispatch_decision([run(status=status, conclusion=None)], HEAD, now=NOW)[0]
                )

    def test_a_stale_queued_run_at_head_does_not_hold_the_schedule(self):
        now = datetime(2026, 9, 22, 7, 0, tzinfo=timezone.utc)
        stuck = run(status="queued", conclusion=None, created_at="2026-09-22T00:00:00Z")
        self.assertTrue(MODULE.dispatch_decision([stuck], HEAD, now=now)[0])
        self.assertFalse(MODULE.dispatch_decision([stuck], HEAD, now=datetime(2026, 9, 22, 5, 0, tzinfo=timezone.utc))[0])

    def test_only_full_suite_ci_runs_on_main_count(self):
        # PR and merge-group runs are not the full suite on main, and another
        # workflow or branch at the same SHA proves nothing about CI on main.
        for overrides in (
            {"event": "pull_request"},
            {"event": "merge_group"},
            {"event": "schedule"},
            {"head_branch": "feature"},
            {"path": ".github/workflows/nightly.yml"},
        ):
            with self.subTest(overrides=overrides):
                self.assertTrue(MODULE.dispatch_decision([run(**overrides)], HEAD)[0])


NOW = datetime(2026, 9, 22, 1, 0, tzinfo=timezone.utc)


def fake_gh(directory, body):
    gh = pathlib.Path(directory) / "gh"
    gh.write_text("#!/bin/sh\n" + body)
    gh.chmod(0o755)


def gate(directory, *extra):
    output = pathlib.Path(directory) / "output"
    result = subprocess.run(
        [sys.executable, str(SCRIPT), "--repo", "test/repo", "gate", "--head-sha", HEAD,
         "--github-output", str(output), *extra],
        env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"]},
        capture_output=True, text=True, timeout=10,
    )
    return result, output.read_text().strip()


class GateTests(unittest.TestCase):
    def test_a_run_in_flight_for_any_commit_holds_the_next_dispatch(self):
        for status in ("queued", "in_progress", "waiting", "pending"):
            with self.subTest(status=status):
                busy = MODULE.in_flight_run([run(head_sha=OTHER, status=status, conclusion=None)], now=NOW)
                self.assertIsNotNone(busy)
        self.assertIsNone(MODULE.in_flight_run([run(head_sha=OTHER)], now=NOW))
        self.assertIsNone(MODULE.in_flight_run([], now=NOW))
        # Only full-suite CI runs on main hold it.
        for overrides in ({"event": "pull_request"}, {"head_branch": "feature"}, {"path": ".github/workflows/nightly.yml"}):
            with self.subTest(overrides=overrides):
                self.assertIsNone(MODULE.in_flight_run([run(status="in_progress", conclusion=None, **overrides)], now=NOW))

    def test_a_stale_in_flight_run_does_not_hold_forever(self):
        # A run GitHub never starts and cannot cancel must not stop every later
        # dispatch, the schedule backstop included.
        stuck = run(status="queued", conclusion=None, created_at="2026-09-21T18:59:59Z")
        fresh = run(status="queued", conclusion=None, created_at="2026-09-21T19:00:01Z")
        self.assertIsNone(MODULE.in_flight_run([stuck], now=NOW))
        self.assertIsNone(MODULE.in_flight_reason([stuck], now=NOW))
        self.assertIsNotNone(MODULE.in_flight_run([fresh], now=NOW))
        self.assertIn("still queued", MODULE.in_flight_reason([fresh], now=NOW))
        # An unreadable timestamp still holds: better one late run than a duplicate.
        self.assertIsNotNone(MODULE.in_flight_run([run(status="queued", conclusion=None, created_at=None)], now=NOW))

    def test_the_batch_gap_holds_until_the_last_run_ended_long_enough_ago(self):
        now = datetime(2026, 9, 22, 1, 0, tzinfo=timezone.utc)
        ended = lambda minute, **kw: run(head_sha=OTHER, updated_at=f"2026-09-22T00:{minute:02d}:00Z", **kw)
        self.assertIn("under the 30 min batch gap", MODULE.gap_reason([ended(40)], 30, now=now))
        self.assertIn("under the 30 min batch gap", MODULE.gap_reason([ended(40, conclusion="cancelled")], 30, now=now))
        self.assertIsNone(MODULE.gap_reason([ended(30)], 30, now=now))
        # The newest ending counts, not the first listed.
        self.assertIsNotNone(MODULE.gap_reason([ended(10), ended(50)], 30, now=now))
        self.assertIsNone(MODULE.gap_reason([ended(40)], 0, now=now))
        self.assertIsNone(MODULE.gap_reason([], 30, now=now))
        self.assertIsNone(MODULE.gap_reason([ended(40, event="push")], 30, now=now))

    def test_gap_minutes_parse(self):
        self.assertEqual(MODULE.parse_minutes(None), MODULE.DEFAULT_GAP_MINUTES)
        self.assertEqual(MODULE.parse_minutes(""), MODULE.DEFAULT_GAP_MINUTES)
        self.assertEqual(MODULE.parse_minutes("45"), 45)
        self.assertEqual(MODULE.parse_minutes("-3"), 0)

    def test_a_recent_run_holds_the_gate(self):
        recent = {**run(head_sha=OTHER), "updated_at": "2999-01-01T00:00:00Z"}
        with tempfile.TemporaryDirectory() as directory:
            fake_gh(directory, f"cat <<'JSON'\n{json.dumps(recent)}\nJSON\n")
            result, output = gate(directory)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "dispatch=false")
        self.assertIn("batch gap", result.stdout)

    def test_a_busy_main_holds_the_gate(self):
        busy = {**run(status="in_progress", conclusion=None, head_sha=OTHER), "created_at": "2999-01-01T00:00:00Z"}
        with tempfile.TemporaryDirectory() as directory:
            fake_gh(directory, f"cat <<'JSON'\n{json.dumps(busy)}\nJSON\n")
            result, output = gate(directory)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(output, "dispatch=false")
        self.assertIn("still in_progress", result.stdout)

    def test_the_completed_run_at_head_does_not_redispatch_itself(self):
        # A run that ends cancelled on an idle main would otherwise loop,
        # and it must hold even when the run lookup fails.
        with tempfile.TemporaryDirectory() as directory:
            fake_gh(directory, "exit 1\n")
            result, output = gate(directory, "--completed-sha", HEAD)
            self.assertEqual(output, "dispatch=false")
            self.assertIn("has not moved", result.stdout)
            (pathlib.Path(directory) / "output").unlink()
            result, output = gate(directory, "--completed-sha", OTHER)
            self.assertEqual(output, "dispatch=true")
            self.assertIn("could not read earlier runs", result.stdout)


class ReportTests(unittest.TestCase):
    def test_latest_tested_run_ignores_cancelled_and_running(self):
        runs = [
            run(id=1, conclusion="failure", created_at="2026-09-22T00:00:00Z"),
            run(id=2, conclusion="success", created_at="2026-09-22T03:00:00Z"),
            run(id=3, conclusion="cancelled", created_at="2026-09-22T06:00:00Z"),
            run(id=4, status="in_progress", conclusion=None, created_at="2026-09-22T09:00:00Z"),
            run(id=5, event="pull_request", conclusion="failure", created_at="2026-09-22T10:00:00Z"),
        ]
        self.assertEqual(MODULE.latest_tested_run(runs)["id"], 2)
        self.assertIsNone(MODULE.latest_tested_run([run(conclusion="cancelled")]))

    def test_older_completion_cannot_change_newer_main_status(self):
        # Use the run IDs from the green/red pair in cmux#82819; delivery
        # order and timestamps here are deliberately controlled.
        for old_result, new_result in (("success", "failure"), ("failure", "success")):
            for in_window in (True, False):
                with self.subTest(old_result=old_result, in_window=in_window):
                    older = run(id=49158033630, run_number=1, conclusion=old_result,
                                created_at="2026-12-12T00:00:00Z")
                    newer = run(id=49186531028, run_number=2, conclusion=new_result,
                                created_at="2026-12-12T01:00:00Z")
                    recent = [newer, older] if in_window else [newer]
                    args = Namespace(repo="test/repo", branch="main", run_id=str(older["id"]), extra_section=None)
                    with patch.object(MODULE, "list_runs", return_value=recent) as read, \
                         patch.object(MODULE, "gh_json_lines", return_value=[older]) as by_id, \
                         patch.object(MODULE, "open_issue", return_value={"number": 7}) as issue, \
                         patch.object(MODULE, "issue_mentions", return_value=True), \
                         patch.object(MODULE, "gh_write", return_value=True) as write:
                        self.assertEqual(MODULE.command_report(args), 0)
                    read.assert_called_once()
                    self.assertEqual(by_id.call_count, 0 if in_window else 1)
                    issue.assert_not_called()
                    write.assert_not_called()

    def test_current_completion_reuses_list_and_ignores_later_cancelled_run(self):
        current = run(id=1, run_number=1, conclusion="success")
        cancelled = run(id=2, run_number=2, conclusion="cancelled",
                        created_at="2026-09-22T01:00:00Z")
        args = Namespace(repo="test/repo", branch="main", run_id="1", extra_section=None)
        with patch.object(MODULE, "list_runs", return_value=[cancelled, current]) as read, \
             patch.object(MODULE, "gh_json_lines", return_value=[current]) as by_id, \
             patch.object(MODULE, "open_issue", return_value={"number": 7}) as issue, \
             patch.object(MODULE, "issue_mentions", return_value=False), \
             patch.object(MODULE, "gh_write", return_value=True) as write:
            self.assertEqual(MODULE.command_report(args), 0)
        read.assert_called_once()
        by_id.assert_not_called()
        issue.assert_called_once()
        self.assertEqual(write.call_count, 2)

    def test_same_second_dispatches_use_workflow_run_number(self):
        older = run(id=1, run_number=10, conclusion="success")
        newer = run(id=2, run_number=11, conclusion="failure")
        self.assertEqual(MODULE.latest_tested_run([older, newer])["id"], 2)
        self.assertEqual(MODULE.latest_tested_run([newer, older])["id"], 2)

    def test_a_transient_gh_read_failure_is_retried(self):
        # Run 46295286884: one `connection reset by peer` failed the whole issue sync.
        calls, pauses = [], []
        reset = subprocess.CalledProcessError(1, ["gh"], stderr='Get "https://api.github.com/...": read tcp: read: connection reset by peer')
        real = MODULE.subprocess.run

        def fake(cmd, **kwargs):
            calls.append(cmd)
            if len(calls) < 3:
                raise reset
            return subprocess.CompletedProcess(cmd, 0, stdout='{"id": 7}\n', stderr="")

        MODULE.subprocess.run = fake
        try:
            self.assertEqual(MODULE.gh_json_lines(["x"], sleep=pauses.append), [{"id": 7}])
        finally:
            MODULE.subprocess.run = real
        self.assertEqual(len(calls), 3)
        self.assertEqual(pauses, list(MODULE.READ_BACKOFF_S[:2]))

    def test_a_permanent_gh_read_failure_is_not_retried(self):
        calls = []
        real = MODULE.subprocess.run

        def fake(cmd, **kwargs):
            calls.append(cmd)
            raise subprocess.CalledProcessError(1, cmd, stderr="gh: Not Found (HTTP 404)")

        MODULE.subprocess.run = fake
        try:
            with self.assertRaises(subprocess.CalledProcessError):
                MODULE.gh_json_lines(["x"], sleep=lambda _s: None)
        finally:
            MODULE.subprocess.run = real
        self.assertEqual(len(calls), 1)

    def _fake_writes(self, outcomes):
        """subprocess.run stand-in: each call takes the next outcome (an exception to raise, or None for ok)."""
        calls = []

        def fake(cmd, **kwargs):
            calls.append(cmd)
            outcome = outcomes[len(calls) - 1]
            if outcome is not None:
                raise outcome
            return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

        return calls, fake

    def _with_fake(self, fake, fn):
        real = MODULE.subprocess.run
        MODULE.subprocess.run = fake
        try:
            return fn()
        finally:
            MODULE.subprocess.run = real

    # Run 48236585982 (2026-12-09): one secondary-limit 403 on the issue comment failed the whole sync job.
    SCRAPING = ("gh: You have exceeded a secondary rate limit ... For more on scraping GitHub and how it may affect "
                "your rights, please review our Terms of Service (HTTP 403)")

    def test_a_secondary_limit_write_is_retried(self):
        limited = subprocess.CalledProcessError(1, ["gh"], stderr=self.SCRAPING)
        calls, fake = self._fake_writes([limited, None])
        pauses = []
        self.assertTrue(self._with_fake(fake, lambda: MODULE.gh_write(["x"], sleep=pauses.append)))
        self.assertEqual(len(calls), 2)
        self.assertEqual(pauses, [MODULE.WRITE_BACKOFF_S[0]])

    def test_a_write_still_limited_warns_instead_of_failing(self):
        limited = subprocess.CalledProcessError(1, ["gh"], stderr="gh: API rate limit exceeded (HTTP 429)")
        calls, fake = self._fake_writes([limited] * 5)
        pauses = []
        self.assertFalse(self._with_fake(fake, lambda: MODULE.gh_write(["x"], sleep=pauses.append)))
        self.assertEqual(len(calls), len(MODULE.WRITE_BACKOFF_S) + 1)
        self.assertLessEqual(sum(pauses), MODULE.WRITE_DEADLINE_S)

    def test_a_long_retry_after_gives_up_within_the_deadline(self):
        limited = subprocess.CalledProcessError(1, ["gh"], stderr="HTTP 429 Retry-After: 3600")
        calls, fake = self._fake_writes([limited] * 5)
        pauses = []
        self.assertFalse(self._with_fake(fake, lambda: MODULE.gh_write(["x"], sleep=pauses.append)))
        self.assertEqual((len(calls), pauses), (1, []))

    def test_any_other_write_failure_still_fails(self):
        denied = subprocess.CalledProcessError(1, ["gh"], stderr="gh: Resource not accessible by integration (HTTP 403)")
        calls, fake = self._fake_writes([denied])
        with self.assertRaises(subprocess.CalledProcessError):
            self._with_fake(fake, lambda: MODULE.gh_write(["x"], sleep=lambda _s: None))
        self.assertEqual(len(calls), 1)

    def test_issue_writes_go_through_the_rate_limit_retry(self):
        report = SCRIPT.read_text().split("def command_report", 1)[1].split("\ndef main", 1)[0]
        self.assertNotIn('"gh", "api"', report)
        self.assertIn("gh_write(", report)

    def test_issue_plan(self):
        plan = MODULE.issue_plan
        self.assertEqual(plan("failure", False, False), "open")
        self.assertEqual(plan("failure", True, False), "comment")
        # workflow_run and the scheduled sweep can both see the same red run.
        self.assertEqual(plan("failure", True, True), "none")
        self.assertEqual(plan("success", True, False), "close")
        self.assertEqual(plan("success", False, False), "none")
        self.assertEqual(plan("cancelled", True, False), "none")

    def test_a_repeat_red_run_edits_its_last_report(self):
        jobs = [{"name": "macos / packages"}]
        failures = [{"kind": "test", "file": "Foo.swift", "line": 3, "test": "FooTests.testBar"}]
        signature = MODULE.red_signature(jobs, failures)
        body = MODULE.failure_body(run(), jobs, "", failures, signature)
        bot = {"id": 5, "user": {"login": "github-actions[bot]"}, "body": body}
        self.assertEqual(MODULE.repeat_report([bot], signature), 5)
        # Different failures, a human reply after it, or a lookalike from someone else post anew.
        other = MODULE.red_signature(jobs, [{**failures[0], "test": "FooTests.testBaz"}])
        self.assertNotEqual(other, signature)
        self.assertIsNone(MODULE.repeat_report([bot], other))
        self.assertIsNone(MODULE.repeat_report([bot, {"id": 6, "user": {"login": "leo"}, "body": "on it"}], signature))
        self.assertIsNone(MODULE.repeat_report([{**bot, "user": {"login": "someone"}}], signature))
        self.assertIsNone(MODULE.repeat_report([], signature))
        # The signature ignores the run, so the next run of the same failures matches.
        self.assertEqual(MODULE.red_signature(list(jobs), list(failures)), signature)

    def test_failure_body_lists_failing_jobs_and_run(self):
        jobs = MODULE.failing_jobs([
            {"name": "macos / app-host (1)", "conclusion": "failure", "html_url": "https://x/1"},
            {"name": "macos / app-host (2)", "conclusion": "success", "html_url": "https://x/2"},
            {"name": "macos / packages", "conclusion": "timed_out", "html_url": "https://x/3"},
        ])
        body = MODULE.failure_body(run(html_url="https://run/1"), jobs)
        self.assertIn("https://run/1", body)
        self.assertIn(HEAD, body)
        self.assertIn("macos / app-host (1)", body)
        self.assertIn("macos / packages", body)
        self.assertNotIn("app-host (2)", body)

    def test_failure_body_lists_concrete_failures_and_the_data_prs_read(self):
        sys.path.insert(0, str(SCRIPT.parent))
        import classify_failures

        failures = [
            {**classify_failures.failure("compile", "Sources/AppDelegate.swift", 20553,
                                         message="cannot find type 'UpdateRelaunchBlockers' in scope"),
             "job": "macos / macOS compile admission"},
            {**classify_failures.failure("test", "CloudTreeOneMachineManyWorkspacesTests.swift", 212, "keeps rows",
                                         "Expectation failed"), "job": "macos / app-host unit tests (2/7)"},
        ]
        body = MODULE.failure_body(run(html_url="https://run/1"), [], "", failures)
        self.assertIn("Failures in the job logs:", body)
        self.assertIn("- compile error in `Sources/AppDelegate.swift:20553` "
                      "`cannot find type 'UpdateRelaunchBlockers' in scope` (macos / macOS compile admission)", body)
        self.assertIn("- `CloudTreeOneMachineManyWorkspacesTests.swift:212` `keeps rows`", body)
        data = classify_failures.parse_main_failures([body])
        self.assertEqual(data["keys"], sorted(classify_failures.failure_key(f) for f in failures))
        # A red run whose logs named nothing still records that, so a PR does not match a stale list.
        self.assertEqual(classify_failures.parse_main_failures([MODULE.failure_body(run(), [], "", [])])["keys"], [])
        self.assertNotIn("cmux-main-failures", MODULE.failure_body(run(), []))

    def test_failure_body_carries_the_attribution_section(self):
        body = MODULE.failure_body(run(), [], "### New since `abc`\n\nrow\n")
        self.assertIn("### New since `abc`", body)
        self.assertIn("closes itself on the next green run", body.split("### New since", 1)[1])
        self.assertEqual(MODULE.read_extra_section(None), "")
        self.assertEqual(MODULE.read_extra_section("/nonexistent/new-failures.md"), "")


class SuiteSelectionTests(unittest.TestCase):
    def test_dispatched_ci_runs_the_full_suite_under_compile_only_policy(self):
        sys.path.insert(0, str(ROOT / "scripts/ci"))
        from choose_ci_suite import wants_full_suite

        for event in ("workflow_dispatch", "schedule"):
            self.assertTrue(wants_full_suite(event, "compile-only", []))
            self.assertTrue(wants_full_suite(event, "compile-only", None))


class WorkflowWiringTests(unittest.TestCase):
    text = WORKFLOW.read_text(encoding="utf-8")

    def test_a_dispatch_never_replaces_a_pending_full_suite_run(self):
        # GitHub keeps one pending run per concurrency group and cancels it when
        # a newer one queues. Two gates that each missed the other's pending run
        # cancelled main's full suite before it started a job (45844217549,
        # 45845203890, 45845498645 on 2026-11-26), so every dispatch has a group
        # of its own, while pushes and pull requests keep theirs.
        import yaml
        sys.path.insert(0, str(ROOT / "tests"))
        from test_ci_pr_runs_cancel_superseded import resolve

        group = yaml.safe_load((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))["concurrency"]["group"]

        def resolved(event, run_id):
            context = {"github": {"workflow": "CI", "ref": "refs/heads/main", "event_name": event,
                                  "run_id": run_id, "event": {"action": None}}}
            return resolve(group, context)

        self.assertNotEqual(resolved("workflow_dispatch", 1), resolved("workflow_dispatch", 2))
        self.assertEqual(resolved("push", 1), resolved("push", 2))
        self.assertEqual(resolved("push", 1), "CI-refs/heads/main")

    def test_the_gate_reads_on_the_app_token(self):
        # The job token's hour ran out and the 15:25Z schedule gate on
        # 2026-11-26 failed open into a dispatch.
        gate = self.text.split("        id: gate\n", 1)[1].split("        run: |\n", 1)[0]
        self.assertIn("GH_TOKEN: ${{ steps.app-token.outputs.token || github.token }}", gate)
        self.assertLess(self.text.index("id: app-token"), self.text.index("id: gate"))

    def test_push_completion_schedule_and_manual_triggers(self):
        self.assertRegex(self.text, r'(?m)^  push:\n    branches: \[main\]$')
        self.assertRegex(self.text, r'(?m)^  schedule:\n    - cron: "23 \*/3 \* \* \*"$')
        # The batch gap's 30-minute tail: every hour at :23 and :38 (off the token hour's ~:55 reset), the report only on the three-hourly entry.
        crons = re.findall(r'(?m)^    - cron: "([^"]+)"$', self.text)
        minutes = set()
        for cron in crons:
            minute, hours = cron.split()[:2]
            spans = [range(24)] if hours == "*" else [range(0, 24, 3)] if hours == "*/3" else [
                range(int(a), int(b) + 1) for a, b in (part.split("-") for part in hours.split(","))]
            minutes |= {hour * 60 + int(minute) for span in spans for hour in span}
        self.assertEqual(minutes, {hour * 60 + m for hour in range(24) for m in (23, 38)})
        self.assertIn("github.event.schedule == '23 */3 * * *'", self.text)
        self.assertIn("\n  workflow_dispatch:\n", self.text)
        self.assertIn("workflows: [CI]", self.text)

    def test_dispatches_ci_on_main(self):
        self.assertIn('gh api -X POST "repos/$GITHUB_REPOSITORY/actions/workflows/ci.yml/dispatches"', self.text)
        self.assertIn("-f ref=main -F return_run_details=true", self.text)
        self.assertIn("steps.gate.outputs.dispatch == 'true'", self.text)

    def test_a_completed_full_suite_run_dispatches_the_next(self):
        dispatch = self.text.split("  dispatch:\n", 1)[1].split("\n  report:\n", 1)[0]
        condition = dispatch.split("    if: ", 1)[1].splitlines()[0]
        self.assertIn("github.event_name != 'workflow_run'", condition)
        self.assertIn("github.event.workflow_run.event == 'workflow_dispatch'", condition)
        self.assertIn("github.event.workflow_run.path == '.github/workflows/ci.yml'", condition)
        self.assertIn("COMPLETED_SHA: ${{ github.event.workflow_run.head_sha }}", dispatch)
        self.assertIn('--completed-sha "$COMPLETED_SHA"', dispatch)

    def dispatch_step(self, answer):
        step = self.text.split("      - name: Dispatch CI on main\n", 1)[1].split("\n  report:\n", 1)[0]
        script = textwrap.dedent(step.split("        run: |\n", 1)[1])
        with tempfile.TemporaryDirectory() as directory:
            fake_gh(directory, f'echo "{answer}"\n' if answer is not None else "exit 1\n")
            return subprocess.run(
                ["bash", "-euo", "pipefail", "-c", script],
                env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"],
                     "GITHUB_REPOSITORY": "test/repo", "GITHUB_STEP_SUMMARY": os.devnull},
                capture_output=True, text=True, timeout=10,
            )

    def test_the_dispatch_step_needs_the_run_it_created(self):
        self.assertEqual(self.dispatch_step("https://github.com/test/repo/actions/runs/1").returncode, 0)
        # A dispatch that names no run, or fails, never passes for a run in flight.
        result = self.dispatch_step("")
        self.assertEqual(result.returncode, 1)
        self.assertIn("returned no run", result.stdout)
        self.assertNotEqual(self.dispatch_step(None).returncode, 0)

    def test_the_dispatch_step_does_not_poll(self):
        step = self.text.split("      - name: Dispatch CI on main\n", 1)[1].split("\n  report:\n", 1)[0]
        self.assertNotIn("sleep", step)

    def test_branch_lookup_failure_still_dispatches(self):
        gate = self.text.split("        id: gate\n", 1)[1].split("      - name: Dispatch CI", 1)[0]
        script = textwrap.dedent(gate.split("        run: |\n", 1)[1])
        for lookup_exit in (1, 0):
            with self.subTest(lookup_exit=lookup_exit), tempfile.TemporaryDirectory() as directory:
                output, result = self.gate_step(script, directory, lookup_exit, FORCE="true")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(output.read_text().strip(), "dispatch=true")
                self.assertIn("Could not read" if lookup_exit else "forced by", result.stdout)
        # After a completed run, a failed lookup must not re-run that commit.
        with tempfile.TemporaryDirectory() as directory:
            output, result = self.gate_step(script, directory, 1, FORCE="false", COMPLETED_SHA=HEAD)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(output.read_text().strip(), "dispatch=false")

    @staticmethod
    def gate_step(script, directory, lookup_exit, **env):
        output = pathlib.Path(directory) / "output"
        gh = pathlib.Path(directory) / "gh"
        gh.write_text(f"#!/bin/sh\necho {HEAD}\nexit {lookup_exit}\n")
        gh.chmod(0o755)
        result = subprocess.run(
            ["bash", "-euo", "pipefail", "-c", script],
            cwd=ROOT,
            env={**os.environ, "PATH": directory + os.pathsep + os.environ["PATH"],
                 "GITHUB_OUTPUT": str(output), "GITHUB_REPOSITORY": "test/repo", **env},
            capture_output=True, text=True, timeout=10,
        )
        return output, result

    def test_never_cancels_in_progress(self):
        self.assertNotRegex(self.text, r"cancel-in-progress:\s*(true|\$\{\{)")
        self.assertEqual(len(re.findall(r"cancel-in-progress: false", self.text)), 2)

    def test_actions_are_pinned_by_sha(self):
        for ref in re.findall(r"uses:\s*(\S+)", self.text):
            if ref.startswith("./"):
                continue  # an action in this repo, read at the checked-out commit
            self.assertRegex(ref, r"@[0-9a-f]{40}$")

    def test_report_installs_bounded_budget_wait_after_token_routing(self):
        report = self.text.split("\n  report:\n", 1)[1]
        token = report.index("run: bash scripts/ci/gh_app_token.sh --install --reads-only")
        budget = report.index("run: bash scripts/ci/gh_budget_wait.sh --install")
        attribution = report.index("- name: Attribute new failures to merged pull requests")
        sync = report.index("- name: Open, update or close the tracking issue")
        self.assertLess(token, budget)
        self.assertLess(budget, attribution)
        self.assertLess(budget, sync)
        wait = int(re.search(r'GH_BUDGET_WAIT_MAX_SECONDS: "(\d+)"', report).group(1))
        job_minutes = int(re.search(r"timeout-minutes: (\d+)", report).group(1))
        attribution_minutes = int(re.search(r"timeout-minutes: (\d+)", report[attribution:]).group(1))
        self.assertGreater(wait, 0)
        self.assertLessEqual(wait + attribution_minutes * 60 + 60, job_minutes * 60)

    def test_report_only_follows_dispatched_ci_on_main(self):
        report = self.text.split("\n  report:\n", 1)[1]
        condition = report.split("    if: ", 1)[1].splitlines()[0]
        self.assertIn("github.event.workflow_run.event == 'workflow_dispatch'", condition)
        self.assertIn("github.event.workflow_run.head_branch == 'main'", condition)
        self.assertIn("github.event_name != 'push'", condition)


if __name__ == "__main__":
    unittest.main()
