#!/usr/bin/env python3
"""The mirror of GitHub's required status checks has to be checked against GitHub.

`REQUIRED_CHECKS` is a copy of a list that lives in a repository ruleset, where
nobody editing this tree can watch it change. Two drifts follow from that, and
neither one turns anything red by itself:

  settings -> tree   an admin adds a required check and no pull request updates
                     the tuple. Every pull request afterwards waits on a
                     context that no workflow produces.
  tree -> reality    a pull request renames the job behind a required check.
                     The tuple and the ruleset still agree with each other, and
                     both now name something nothing reports.

`tests/test_ci_merge_queue_required_checks.py` can see neither: it reads the
tuple and the workflows, which is the copy, never the source. These cases cover
`scripts/ci/required_status_checks.py`, which asks GitHub. They run over fixture
payloads so the guard lane stays offline; the live call belongs to
`.github/workflows/required-checks-drift.yml`.

What the fixtures mostly encode is the fail-closed rule. A reconciliation that
cannot read its source and reports success is the exact bug being fixed here,
so every unreadable, empty or unrecognised payload has to raise instead.
"""

from __future__ import annotations

import importlib.util
import json
import sys
import os
import time
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/required_status_checks.py"
WORKFLOW = ROOT / ".github/workflows/required-checks-drift.yml"
MERGE_QUEUE_GUARD = ROOT / "tests/test_ci_merge_queue_required_checks.py"

SPEC = importlib.util.spec_from_file_location("required_status_checks", SCRIPT)
checks = importlib.util.module_from_spec(SPEC)
assert SPEC.loader is not None
sys.modules["required_status_checks"] = checks
SPEC.loader.exec_module(checks)


def rules(*contexts: str, other_rules: bool = True) -> list[dict]:
    """The shape of GET /repos/{owner}/{repo}/rules/branches/{branch}."""
    payload: list[dict] = []
    if other_rules:
        payload += [{"type": "deletion"}, {"type": "non_fast_forward"}]
    payload.append(
        {
            "type": "required_status_checks",
            "parameters": {
                "strict_required_status_checks_policy": False,
                "required_status_checks": [
                    {"context": context, "integration_id": 15368} for context in contexts
                ],
            },
            "ruleset_id": 15917555,
        }
    )
    return payload


def check_runs(*names: str) -> dict:
    return {"total_count": len(names), "check_runs": [{"name": name} for name in names]}


def statuses(*contexts: str) -> dict:
    return {"state": "success", "statuses": [{"context": context} for context in contexts]}


class ContextsFromRules(unittest.TestCase):
    def test_reads_the_live_contexts(self) -> None:
        self.assertEqual(
            checks.contexts_from_rules(rules("ci-status", "web-validation")),
            frozenset({"ci-status", "web-validation"}),
        )

    def test_unions_every_ruleset_that_requires_checks(self) -> None:
        # Several rulesets can apply to one branch; each contributes contexts.
        payload = rules("ci-status") + rules("Web complexity", other_rules=False)
        self.assertEqual(
            checks.contexts_from_rules(payload),
            frozenset({"ci-status", "Web complexity"}),
        )

    def test_no_required_status_checks_rule_is_an_error(self) -> None:
        # Protection removed, or the endpoint answered about the wrong branch.
        # Either way the tuple cannot be reconciled, so this must not pass.
        with self.assertRaises(checks.DriftCheckError):
            checks.contexts_from_rules([{"type": "deletion"}])

    def test_a_rule_requiring_nothing_is_an_error(self) -> None:
        with self.assertRaises(checks.DriftCheckError):
            checks.contexts_from_rules(rules())

    def test_an_error_body_is_an_error(self) -> None:
        # A 404 body is a dict, not a list. Reading `.get` off it and finding
        # no rules is how a silent pass would happen.
        with self.assertRaises(checks.DriftCheckError):
            checks.contexts_from_rules({"message": "Not Found", "status": "404"})

    def test_an_unrecognised_rule_shape_is_an_error(self) -> None:
        with self.assertRaises(checks.DriftCheckError):
            checks.contexts_from_rules(
                [{"type": "required_status_checks", "parameters": {"required_status_checks": "all"}}]
            )


class ReportedContexts(unittest.TestCase):
    def test_unions_check_runs_and_commit_statuses(self) -> None:
        # A required context can be an Actions check run or a legacy commit
        # status. Reading only one endpoint would report the other as phantom.
        self.assertEqual(
            checks.reported_contexts(check_runs("ci-status"), statuses("web-validation")),
            frozenset({"ci-status", "web-validation"}),
        )

    def test_a_commit_with_no_checks_is_empty_not_an_error(self) -> None:
        self.assertEqual(checks.reported_contexts(check_runs(), statuses()), frozenset())

    def test_an_error_body_is_an_error(self) -> None:
        with self.assertRaises(checks.DriftCheckError):
            checks.reported_contexts({"message": "Not Found"}, statuses("ci-status"))

    def test_required_contexts_after_the_first_api_page_are_not_phantoms(self) -> None:
        client = checks.GitHub("example/repo", None)
        first_checks = check_runs(*(f"guard-{i}" for i in range(100)))
        first_statuses = statuses(*(f"status-{i}" for i in range(100)))

        def page(route):
            later = route.endswith("&page=2")
            if "/check-runs?" in route:
                return check_runs("required-check") if later else first_checks
            if "/status?" in route:
                return statuses("required-status") if later else first_statuses
            raise AssertionError(route)

        with mock.patch.object(client, "get", side_effect=page):
            reported = client.reported_on("head")
        found = checks.findings(
            live={"required-check", "required-status"},
            committed={"required-check", "required-status"},
            reported_by_commit={"head": reported},
        )
        self.assertTrue(found.ok(), found.report())

    def test_merged_sample_can_follow_a_page_of_unmerged_closures(self) -> None:
        client = checks.GitHub("example/repo", None)
        with mock.patch.object(client, "get", side_effect=[
            [{"merged_at": None}] * 100,
            [{"merged_at": "2026-10-12T00:00:00Z", "head": {"sha": "merged-head"}}],
        ]):
            self.assertEqual(client.merged_heads("main", 1), ["merged-head"])


class QuotaOutcome(unittest.TestCase):
    """Run 46302705482: both tokens' budgets were spent and the red read as drift."""

    @staticmethod
    def refusal(status: int, remaining: str | None, reset: str = "1795984200"):
        import email.message
        import io
        import urllib.error
        headers = email.message.Message()
        if remaining is not None:
            headers["x-ratelimit-remaining"] = remaining
            headers["x-ratelimit-reset"] = reset
        return urllib.error.HTTPError(
            "https://api.github.com/x", status, "Forbidden", headers,
            io.BytesIO(b'{"message": "API rate limit exceeded for installation"}'),
        )

    def run_get(self, *errors):
        client = checks.GitHub("example/repo", "app", "workflow")
        with mock.patch.object(client, "_get", side_effect=list(errors)):
            with self.assertRaises(checks.DriftCheckError) as caught:
                client.get("/repos/example/repo/pulls?state=closed")
        return str(caught.exception)

    def test_both_budgets_spent_names_the_quota_and_its_reset(self) -> None:
        text = self.run_get(self.refusal(403, "0"), self.refusal(403, "0"))
        self.assertTrue(text.startswith("required-checks.rate-limited "), text)
        marker = json.loads(text.splitlines()[0].split(" ", 1)[1])
        self.assertEqual(
            marker, {"endpoint": "/repos/example/repo/pulls", "status": 403, "reset": 1795984200, "graded": False}
        )

    def test_a_403_with_budget_left_is_not_a_quota_outcome(self) -> None:
        text = self.run_get(self.refusal(403, "0"), self.refusal(403, "4999"))
        self.assertNotIn("rate-limited", text)

    def test_quota_text_in_a_body_without_the_header_is_not_a_quota_outcome(self) -> None:
        text = self.run_get(self.refusal(403, "0"), self.refusal(403, None))
        self.assertNotIn("rate-limited", text)

    def test_the_quota_outcome_still_fails_the_step(self) -> None:
        def refuse(*_a, **_k):
            raise checks.DriftCheckError("required-checks.rate-limited {}")
        with mock.patch.dict("os.environ", {"GH_REPO": "example/repo"}), \
                mock.patch.object(checks.GitHub, "branch_rules", side_effect=refuse):
            self.assertEqual(checks.main(), 1)


class Reads(unittest.TestCase):
    """Run 46302705482 (2026-11-29 19:46Z) went red on an installation rate-limit 403 on both tokens that reset
    minutes later. The last token's read waits out a named reset inside JOB_END_EPOCH; the first token's limit
    goes to the fallback at once; a permission 403 and a limit that outlasts the waits still fail closed."""

    LIMIT = b'{"message": "API rate limit exceeded for installation"}'

    @staticmethod
    def refused(code=403, body=LIMIT, **headers):
        import email.message
        import io
        import urllib.error
        message = email.message.Message()
        for name, value in headers.items():
            message[name.replace("_", "-")] = value
        return urllib.error.HTTPError("https://api.github.com/x", code, "refused", message, io.BytesIO(body))

    @staticmethod
    def ok(payload=b"[]"):
        response = mock.MagicMock()
        response.__enter__.return_value.read.return_value = payload
        return response

    def limit(self):
        return self.refused(x_ratelimit_remaining="0", x_ratelimit_reset="1000")

    def read(self, client, answers):
        slept = []
        with mock.patch.object(checks.urllib.request, "urlopen", side_effect=answers) as urlopen, \
                mock.patch.object(checks.time, "time", return_value=900.0), \
                mock.patch.object(checks.time, "sleep", side_effect=slept.append):
            try:
                return client.get("/repos/example/repo/pulls"), slept, urlopen.call_count
            except checks.DriftCheckError as error:
                return error, slept, urlopen.call_count

    def test_the_last_token_waits_out_a_named_reset_and_reads_again(self) -> None:
        got, slept, calls = self.read(checks.GitHub("example/repo", "token"), [self.limit(), self.ok()])
        self.assertEqual((got, slept, calls), ([], [100.0 + checks.GitHub.RESET_SLACK_S], 2))

    def test_the_first_token_hands_a_limit_to_the_fallback_without_waiting(self) -> None:
        got, slept, calls = self.read(checks.GitHub("example/repo", "bot", "workflow"), [self.limit(), self.ok()])
        self.assertEqual((got, slept, calls), ([], [], 2))

    def test_both_tokens_limited_waits_on_the_fallback(self) -> None:
        got, slept, calls = self.read(checks.GitHub("example/repo", "bot", "workflow"),
                                      [self.limit(), self.limit(), self.ok()])
        self.assertEqual((got, len(slept), calls), ([], 1, 3))

    def test_a_permission_refusal_is_never_waited_on(self) -> None:
        got, slept, calls = self.read(checks.GitHub("example/repo", "token"),
                                      [self.refused(body=b'{"message": "Resource not accessible"}')])
        self.assertIsInstance(got, checks.DriftCheckError)
        self.assertEqual((slept, calls), ([], 1))

    def test_a_limit_that_outlasts_the_waits_still_fails_closed(self) -> None:
        got, slept, calls = self.read(checks.GitHub("example/repo", "token"), [self.limit()] * 3)
        self.assertRegex(str(got), "HTTP 403: .*rate limit")
        self.assertTrue(str(got).startswith("required-checks.rate-limited "), got)  # #69132's marker still names it
        self.assertEqual((len(slept), calls), (checks.GitHub.RATE_LIMIT_WAITS, 3))

    def test_a_reset_past_the_job_deadline_fails_at_once_naming_it(self) -> None:
        # Review finding F1 on #69147: with the real time.sleep, a reset past JOB_END_EPOCH must not sleep into
        # the runner's kill. job_deadline.sleep prints the named ::error and raises SystemExit(1), which passes
        # get()'s HTTPError handling on purpose: the ::error already names the limit and its reset, and the step
        # fails now with nothing left that could still read the budget.
        import contextlib
        import io
        now = time.time()
        limit = self.refused(x_ratelimit_remaining="0", x_ratelimit_reset=str(int(now) + 3600))
        stderr = io.StringIO()
        with mock.patch.dict(os.environ, {"JOB_END_EPOCH": str(int(now) + 120)}), \
                mock.patch.object(checks.urllib.request, "urlopen", side_effect=[limit]) as urlopen, \
                contextlib.redirect_stderr(stderr), contextlib.redirect_stdout(io.StringIO()), \
                self.assertRaises(SystemExit) as raised:
            checks.GitHub("example/repo", "token").get("/repos/example/repo/pulls")
        self.assertEqual((raised.exception.code, urlopen.call_count), (1, 1))
        self.assertRegex(stderr.getvalue(), r"::error title=GitHub rate limit::GET /repos/example/repo/pulls: "
                                            r"rate-limited until \d\d:\d\dZ; not waiting")

    def test_the_job_records_its_deadline_inside_its_timeout(self) -> None:
        self.assertIn('JOB_END_EPOCH=$(( $(date +%s) + 10 * 60 - 60 ))', WORKFLOW.read_text())


class Findings(unittest.TestCase):
    sample = {"aaa": frozenset({"ci-status", "web-validation"})}

    def test_agreement_is_clean(self) -> None:
        found = checks.findings(
            live=frozenset({"ci-status", "web-validation"}),
            committed=("ci-status", "web-validation"),
            reported_by_commit=self.sample,
        )
        self.assertTrue(found.ok())
        self.assertEqual((found.unmirrored, found.stale, found.unproduced), ((), (), ()))

    def test_a_required_check_missing_from_the_tuple(self) -> None:
        # The headline bug: an admin added "Nightly smoke", nobody edited the
        # tuple, and the merge queue guard stayed green.
        found = checks.findings(
            live=frozenset({"ci-status", "Nightly smoke"}),
            committed=("ci-status",),
            reported_by_commit={"aaa": frozenset({"ci-status", "Nightly smoke"})},
        )
        self.assertFalse(found.ok())
        self.assertEqual(found.unmirrored, ("Nightly smoke",))

    def test_a_tuple_entry_github_no_longer_requires(self) -> None:
        # The opposite direction. Harmless to the queue, but the merge queue
        # guard is spending its assertion on a check nothing gates on.
        found = checks.findings(
            live=frozenset({"ci-status"}),
            committed=("ci-status", "web-validation"),
            reported_by_commit=self.sample,
        )
        self.assertFalse(found.ok())
        self.assertEqual(found.stale, ("web-validation",))

    def test_a_required_check_nothing_produces(self) -> None:
        # Settings and tree agree; the producing job was renamed. Pull requests
        # hang on "Expected - Waiting for status to be reported".
        found = checks.findings(
            live=frozenset({"ci-status", "web-validation"}),
            committed=("ci-status", "web-validation"),
            reported_by_commit={"aaa": frozenset({"ci-status"}), "bbb": frozenset({"ci-status"})},
        )
        self.assertFalse(found.ok())
        self.assertEqual(found.unproduced, ("web-validation",))

    def test_reporting_on_one_sampled_commit_is_enough(self) -> None:
        # A path-filtered check does not report on every merge. Only a context
        # that reported on nothing at all is evidence of a phantom.
        found = checks.findings(
            live=frozenset({"ci-status", "web-validation"}),
            committed=("ci-status", "web-validation"),
            reported_by_commit={"aaa": frozenset({"ci-status"}), "bbb": frozenset({"web-validation"})},
        )
        self.assertTrue(found.ok())

    def test_an_empty_sample_is_an_error(self) -> None:
        # No merged pull requests read means no verdict on production. Saying
        # "nothing to check, pass" is how this class of guard fails silently.
        with self.assertRaises(checks.DriftCheckError):
            checks.findings(
                live=frozenset({"ci-status"}),
                committed=("ci-status",),
                reported_by_commit={},
            )

    def test_the_report_names_every_finding(self) -> None:
        found = checks.findings(
            live=frozenset({"Nightly smoke"}),
            committed=("ci-status",),
            reported_by_commit={"aaa": frozenset()},
        )
        report = found.report()
        for expected in ("Nightly smoke", "ci-status", SCRIPT.name):
            self.assertIn(expected, report)


class Wiring(unittest.TestCase):
    def test_reconciles_the_required_web_status(self) -> None:
        live = checks.contexts_from_rules(rules(
            "CLA Assistant", "CLA policy guard", "backend migrations applied", "web / Web status"
        ))
        reported = checks.reported_contexts(check_runs(*live), statuses())
        found = checks.findings(
            live=live,
            committed=checks.REQUIRED_CHECKS,
            reported_by_commit={"merged-head": reported},
        )
        self.assertTrue(found.ok(), found.report())

    def test_the_merge_queue_guard_reads_this_tuple(self) -> None:
        # One copy. If the guard declares REQUIRED_CHECKS itself again, the
        # reconciliation above verifies a tuple nothing else consumes.
        source = MERGE_QUEUE_GUARD.read_text(encoding="utf-8")
        self.assertNotIn("REQUIRED_CHECKS = (", source)
        self.assertIn("required_status_checks", source)

    def test_the_committed_tuple_is_non_empty_and_sorted_by_nothing_but_itself(self) -> None:
        self.assertTrue(checks.REQUIRED_CHECKS)
        self.assertEqual(len(set(checks.REQUIRED_CHECKS)), len(checks.REQUIRED_CHECKS))

    def test_a_workflow_makes_the_live_call_on_a_schedule(self) -> None:
        # Nothing in the tree changes when an admin edits protection, so a
        # trigger that waits for a relevant push would wait forever.
        source = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("schedule:", source)
        self.assertIn("cron:", source)
        self.assertIn(f"python3 {SCRIPT.relative_to(ROOT)}", source)


if __name__ == "__main__":
    unittest.main(verbosity=2)
