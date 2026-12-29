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
import sys
import tempfile
import time
import unittest
from pathlib import Path
from unittest import mock


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/required_status_checks.py"
WORKFLOW = ROOT / ".github/workflows/required-checks-drift.yml"
MERGE_QUEUE_GUARD = ROOT / "tests/test_ci_merge_queue_required_checks.py"

# Imported by name, never loaded by path: one module object per file (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import required_status_checks as checks  # noqa: E402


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

    def test_a_rate_limit_that_names_its_end_is_waited_out_not_failed(self) -> None:
        # cmux#79672 run 48976409048: one 403 "API rate limit exceeded for installation" failed the PR's check.
        client = checks.GitHub("example/repo", None)
        answers = [
            (403, b'{"message": "API rate limit exceeded for installation."}',
             {"x-ratelimit-remaining": "0", "x-ratelimit-reset": "1060"}),
            (200, b'{"check_runs": []}', {}),
        ]
        slept = []
        real = checks.gh_http.request

        def fake(request, seconds, **kwargs):
            return real(request, seconds, sleep=slept.append, now=lambda: 1000.0, log=lambda line: None, **kwargs)

        with mock.patch.object(checks.gh_http.deadline_http, "request",
                               side_effect=lambda *a, **k: (answers[0][0], answers[0][1],
                                                            checks.gh_http.deadline_http.Headers(answers.pop(0)[2]))), \
                mock.patch.object(checks.gh_http, "request", side_effect=fake):
            self.assertEqual(client.get("/repos/example/repo/commits/x/check-runs?per_page=100"), {"check_runs": []})
        self.assertEqual(len(slept), 1)
        self.assertGreater(slept[0], 0)

    def test_a_permission_403_is_still_a_failure(self) -> None:
        client = checks.GitHub("example/repo", None)
        with mock.patch.object(checks.gh_http, "request", return_value=(403, b'{"message": "Resource not accessible"}', {})):
            with self.assertRaises(checks.DriftCheckError):
                client.get("/repos/example/repo/rules/branches/main")

    def test_a_rate_limit_past_the_bound_fails_named_with_its_reset(self) -> None:
        # cmux run 48988833293 (PR #81339, 2026-12-12 15:02Z): a 403 "API rate limit exceeded for installation"
        # read as "failed with HTTP 403", the same words as a permission refusal, so it was taken for the PR's red.
        client = checks.GitHub("example/repo", None)
        reset = int(time.time()) + 3600
        headers = checks.gh_http.deadline_http.Headers({"x-ratelimit-remaining": "0", "x-ratelimit-reset": str(reset)})
        with mock.patch.object(checks.gh_http, "request", return_value=(
                403, b'{"message": "API rate limit exceeded for installation."}', headers)):
            with self.assertRaises(checks.DriftCheckError) as caught:
                client.get("/repos/example/repo/commits/x/check-runs?per_page=100")
        message = str(caught.exception)
        self.assertIn("rate limited until " + time.strftime("%H:%MZ", time.gmtime(reset + 1)), message)
        self.assertNotIn("failed with HTTP", message)

    def test_a_secondary_rate_limit_is_named_too(self) -> None:
        client = checks.GitHub("example/repo", None)
        with mock.patch.object(checks.gh_http, "request", return_value=(
                403, b'{"message": "You have exceeded a secondary rate limit."}', checks.gh_http.deadline_http.Headers({}))):
            with self.assertRaises(checks.DriftCheckError) as caught:
                client.get("/repos/example/repo/pulls?state=closed")
        self.assertIn("rate limited", str(caught.exception))

    def test_a_permission_403_names_no_rate_limit(self) -> None:
        client = checks.GitHub("example/repo", None)
        with mock.patch.object(checks.gh_http, "request", return_value=(
                403, b'{"message": "Resource not accessible by integration"}', checks.gh_http.deadline_http.Headers({}))):
            with self.assertRaises(checks.DriftCheckError) as caught:
                client.get("/repos/example/repo/rules/branches/main")
        self.assertIn("failed with HTTP 403", str(caught.exception))
        self.assertNotIn("rate limited", str(caught.exception))

    def test_a_spent_read_token_is_read_again_with_the_workflow_token(self) -> None:
        # The job reads on the cmux-bot App's own budget; github.token's pool is only the fallback.
        client = checks.GitHub("example/repo", "bot-token", "workflow-token")
        limited = checks.gh_http.deadline_http.Headers(
            {"x-ratelimit-remaining": "0", "x-ratelimit-reset": str(int(time.time()) + 3600)})
        seen = []

        def answer(request, seconds, **kwargs):
            seen.append((request.get_header("Authorization"), kwargs.get("rate_budget_s")))
            if len(seen) == 1:
                return 403, b'{"message": "API rate limit exceeded for installation."}', limited
            return 200, b'{"check_runs": []}', checks.gh_http.deadline_http.Headers({})

        with mock.patch.object(checks.gh_http, "request", side_effect=answer):
            self.assertEqual(client.get("/repos/example/repo/commits/x/check-runs?per_page=100"), {"check_runs": []})
        self.assertEqual(seen, [("Bearer bot-token", 0.0), ("Bearer workflow-token", checks.RATE_LIMIT_WAIT_S)])

    def test_merged_sample_can_follow_a_page_of_unmerged_closures(self) -> None:
        client = checks.GitHub("example/repo", None)
        with mock.patch.object(client, "get", side_effect=[
            [{"merged_at": None}] * 100,
            [{"merged_at": "2026-10-12T00:00:00Z", "head": {"sha": "merged-head"}}],
        ]):
            self.assertEqual(client.merged_heads("main", 1), ["merged-head"])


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


class PerBranch(unittest.TestCase):
    """Required checks are per branch: a guard checks the list of the branch its tree targets."""

    CMUX = {"GITHUB_REPOSITORY": "manaflow-ai/cmux"}

    def test_main_keeps_its_whole_list(self) -> None:
        self.assertEqual(checks.REQUIRED_CHECKS_BY_BRANCH["main"], checks.REQUIRED_CHECKS)
        self.assertLessEqual({"CLA Assistant", "CLA policy guard", "backend migrations applied", "web / Web status"},
                             set(checks.REQUIRED_CHECKS_BY_BRANCH["main"]))

    def test_a_ruleset_with_no_required_checks_rule_requires_nothing(self) -> None:
        self.assertEqual(checks.required_contexts([{"type": "deletion"}, {"type": "pull_request"}]), frozenset())
        self.assertEqual(checks.required_contexts(rules("a", "b")), frozenset({"a", "b"}))
        with self.assertRaises(checks.DriftCheckError):
            checks.required_contexts({"message": "Not Found"})

    def test_the_branch_comes_from_the_run_then_the_tree_then_main(self) -> None:
        with tempfile.TemporaryDirectory() as bare, tempfile.TemporaryDirectory() as marked:
            (Path(marked) / ".github").mkdir()
            (Path(marked) / checks.BRANCH_MARKER).write_text("feat-cmux-next\n", encoding="utf-8")
            cases = [
                (bare, {}, "main"),
                (marked, {}, "feat-cmux-next"),
                (bare, {**self.CMUX, "GITHUB_BASE_REF": "feat-cmux-next", "GITHUB_REF": "refs/pull/1/merge"},
                 "feat-cmux-next"),
                (bare, {**self.CMUX, "GITHUB_REF": "refs/heads/gh-readonly-queue/feat-cmux-next/pr-1-abc"},
                 "feat-cmux-next"),
                (marked, {**self.CMUX, "GITHUB_REF": "refs/heads/main"}, "main"),
                # A stacked base names no listed branch: the tree's marker decides.
                (marked, {**self.CMUX, "GITHUB_BASE_REF": "lane/x", "GITHUB_REF": "refs/pull/1/merge"},
                 "feat-cmux-next"),
                # Another repository's run (cmux-infra's guards) names its own branches, not the tree's.
                (marked, {"GITHUB_REPOSITORY": "manaflow-ai/cmux-infra", "GITHUB_REF": "refs/heads/main"},
                 "feat-cmux-next"),
                (bare, {checks.BRANCH_OVERRIDE_ENV: "feat-cmux-next"}, "feat-cmux-next"),
            ]
            for root, environ, want in cases:
                with self.subTest(root=root == marked, environ=environ):
                    self.assertEqual(checks.checkout_branch(root, environ), want)
            self.assertEqual(checks.required_checks_for(bare, {}), checks.REQUIRED_CHECKS)
            with self.assertRaises(checks.DriftCheckError):
                checks.checkout_branch(bare, {checks.BRANCH_OVERRIDE_ENV: "nope"})
            (Path(marked) / checks.BRANCH_MARKER).write_text("nope\n", encoding="utf-8")
            with self.assertRaises(checks.DriftCheckError):
                checks.checkout_branch(marked, {})


class RequiredChecksAndRedCommentConcurrency(unittest.TestCase):
    def test_reported_on_fetches_check_runs_and_statuses_concurrently(self) -> None:
        import threading
        client = checks.GitHub("example/repo", None)
        barrier = threading.Barrier(2, timeout=5.0)

        def fake_get(route: str):
            barrier.wait()
            if "/check-runs?" in route:
                return check_runs("c1")
            if "/status?" in route:
                return statuses("s1")
            raise AssertionError(route)

        with mock.patch.object(client, "get", side_effect=fake_get):
            got = client.reported_on("abc")
        self.assertEqual(got, frozenset({"c1", "s1"}))

    def test_main_runs_rules_heads_and_sampled_commits_concurrently(self) -> None:
        import io
        import threading
        from contextlib import redirect_stdout
        init_barrier = threading.Barrier(2, timeout=5.0)
        head_barrier = threading.Barrier(2, timeout=5.0)

        def fake_rules(self_gh, branch: str):
            init_barrier.wait()
            return rules(*checks.REQUIRED_CHECKS)

        def fake_heads(self_gh, branch: str, limit: int):
            init_barrier.wait()
            return ["sha1", "sha2"]

        def fake_reported(self_gh, sha: str):
            head_barrier.wait()
            return frozenset(checks.REQUIRED_CHECKS)

        buf = io.StringIO()
        with mock.patch.dict(checks.os.environ, {"GH_REPO": "example/repo", "GITHUB_STEP_SUMMARY": ""}, clear=False), \
                mock.patch.object(checks.GitHub, "branch_rules", fake_rules), \
                mock.patch.object(checks.GitHub, "merged_heads", fake_heads), \
                mock.patch.object(checks.GitHub, "reported_on", fake_reported), \
                redirect_stdout(buf):
            rc = checks.main()
        self.assertEqual(rc, 0, buf.getvalue())

    def test_pr_red_checks_comment_parallel_pages_and_rest_signatures(self) -> None:
        import threading
        import urllib.parse
        import pr_red_checks_comment as prrc

        gh = prrc.GitHub("https://api.github.com", "o/r", "tok")
        page_barrier = threading.Barrier(2, timeout=5.0)

        def fake_page_call(method, path, payload=None):
            page = int(urllib.parse.parse_qs(urllib.parse.urlsplit(path).query)["page"][0])
            if page == 1:
                return {"total_count": 250, "check_runs": [{"id": i} for i in range(100)]}
            page_barrier.wait()
            n = 100 if page == 2 else 50
            return {"total_count": 250, "check_runs": [{"id": page * 100 + i} for i in range(n)]}

        with mock.patch.object(gh, "call", side_effect=fake_page_call):
            items = gh.pages("/repos/o/r/commits/abc/check-runs?filter=latest", key="check_runs")
        self.assertEqual(len(items), 250)

        # run_signature() fetches job steps and annotations concurrently on REST fallback.
        sig_barrier = threading.Barrier(2, timeout=5.0)

        def fake_sig_call(method, path, payload=None):
            sig_barrier.wait()
            if "/actions/jobs/" in path:
                return {"steps": [{"name": "lint", "conclusion": "failure"}]}
            if "/annotations?" in path:
                return [{"annotation_level": "failure", "message": "err1"}]
            raise AssertionError(path)

        with mock.patch.object(gh, "call", side_effect=fake_sig_call):
            sig = prrc.run_signature(gh, {"id": 42})
        self.assertEqual(sig, ["step `lint`", "`err1`"])

        # base_lines() resolves multiple red checks concurrently when not in gh.details.
        lines_barrier = threading.Barrier(2, timeout=5.0)
        pr_runs = [
            {"id": 1, "name": "web / lint", "status": "completed", "conclusion": "failure", "started_at": "2026-01-01T00:00:00Z"},
            {"id": 2, "name": "web / test", "status": "completed", "conclusion": "failure", "started_at": "2026-01-01T00:00:00Z"},
        ]
        base_runs = [
            {"id": 11, "name": "web / lint", "status": "completed", "conclusion": "success", "started_at": "2026-01-01T00:00:00Z"},
            {"id": 12, "name": "web / test", "status": "completed", "conclusion": "success", "started_at": "2026-01-01T00:00:00Z"},
        ]

        def fake_run_sig(_gh, run):
            lines_barrier.wait()
            return [f"step `s-{run['id']}`"]

        with mock.patch.object(prrc, "prefetch_details"), \
                mock.patch.object(prrc, "run_signature", side_effect=fake_run_sig):
            got = prrc.base_lines(gh, pr_runs, "b" * 40, prefetched={"b" * 40: base_runs})
        self.assertEqual(sorted(got.keys()), ["web / lint", "web / test"])
        self.assertIn("NEW: green on the base", got["web / lint"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
