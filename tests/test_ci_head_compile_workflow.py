#!/usr/bin/env python3
"""cmux-next head compile report: a no-verdict run is cancelled even when github.token's hour is spent.

Run 48337126543 (2026-12-09) compiled its head green with no verdict; the report job's cancel used only
github.token, read "API rate limit exceeded for installation", and the job went red on a head that compiles.
The cancel now tries the CI pool's App tokens (each its own hour) before github.token, and still fails rather
than ending green when every token refuses, so an unverified head is never the next run's verified base.
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
try:
    import yaml
except ImportError:  # the repository's vendored copy
    sys.path.insert(0, str(ROOT / "scripts/ci/_vendor"))
    import yaml

WORKFLOW = ROOT / ".github/workflows/cmux-next-head-compile.yml"
NO_VERDICT_IF = (
    "${{ needs.compile-fleet.outputs.verdict != 'pass' && needs.compile-fleet.outputs.verdict != 'fail' }}"
)


def report_steps():
    doc = yaml.safe_load(WORKFLOW.read_text())
    return doc["jobs"]["report"]["steps"]


def step_named(steps, prefix):
    for index, step in enumerate(steps):
        if step.get("name", "").startswith(prefix):
            return index, step
    raise AssertionError(f"no report step named {prefix!r}")


def no_verdict_branch(script: str) -> str:
    start = script.index("No verdict ($VERDICT)")
    end = script.index(";;", start)
    return script[start:end]


class HeadCompileGatewayCheckout(unittest.TestCase):
    def test_gateway_checks_out_ci_files_and_routes_from_git_history(self):
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["compile-fleet"]["steps"]
        _, checkout = step_named(steps, "Checkout the head")
        _, plan = step_named(steps, "Plan the checks")
        options = checkout["with"]
        self.assertIs(options["sparse-checkout-cone-mode"], False)
        # .github/actions/ci-infra-lay rides along once the job lays ci-stable itself (RFD 0284, #81601's batches).
        paths = [p for p in options["sparse-checkout"].splitlines() if p and p != ".github/actions/ci-infra-lay"]
        self.assertEqual(paths, ["/scripts/ci/", "/.gitmodules"])
        self.assertIs(options["submodules"], False)
        self.assertEqual(options["ref"], "${{ inputs.head || github.sha }}")
        self.assertIn("--filter=blob:none", plan["run"])
        self.assertIn('git diff --no-renames --name-only "$base" "$HEAD_SHA"', plan["run"])
        self.assertIn("scripts/ci/head_compile.py plan", plan["run"])


class HeadCompileNoVerdictCancel(unittest.TestCase):
    def test_pool_tokens_are_minted_before_the_report_step(self):
        steps = report_steps()
        checkout_at, checkout = step_named(steps, "Check out the CI pool token helper")
        lay_at, lay = step_named(steps, "Lay ci-stable scripts/ci")
        mint_at, mint = step_named(steps, "Mint the CI pool's tokens")
        report_at, report = step_named(steps, "Open, update or close the head's compile issue")
        self.assertLess(checkout_at, lay_at)
        self.assertLess(lay_at, mint_at)
        self.assertLess(mint_at, report_at)
        for step in (checkout, lay):
            self.assertEqual(step.get("if"), NO_VERDICT_IF)
        for step in (checkout, lay, mint):
            # A mint that cannot run must not turn the report red by itself.
            self.assertIs(step.get("continue-on-error"), True)
        self.assertEqual(lay["id"], "ci_scripts")
        self.assertEqual(
            mint.get("if"),
            NO_VERDICT_IF[:-3] + " && steps.ci_scripts.outcome == 'success' }}",
        )
        # A missing overlay skips the optional helper, preserving the native token fallback.
        self.assertNotIn("if", report)
        self.assertIn("/scripts/ci/ci_pool_tokens.py", checkout["with"]["sparse-checkout"])
        self.assertIn("scripts/ci/ci_pool_tokens.py", mint["run"])
        self.assertEqual(mint["env"]["CI_POOL_PERMISSIONS"], '{"actions":"write"}')

    def test_cancel_tries_pool_tokens_before_github_token(self):
        _, report = step_named(report_steps(), "Open, update or close the head's compile issue")
        branch = no_verdict_branch(report["run"])
        loop = branch[branch.index("for t in"):]
        pool = loop.index("CI_POOL_GH_TOKEN:-")
        spares = loop.index("CI_POOL_GH_TOKEN_SPARES")
        fallback = loop.index('"$GH_TOKEN"')
        self.assertLess(pool, spares)
        self.assertLess(spares, fallback)
        self.assertIn('GH_TOKEN="$t" gh run cancel "$GITHUB_RUN_ID" && exit 0', loop)

    def test_every_token_refused_is_red_never_green(self):
        _, report = step_named(report_steps(), "Open, update or close the head's compile issue")
        branch = no_verdict_branch(report["run"])
        tail = branch[branch.index("done"):]
        self.assertIn("::error", tail)
        self.assertIn("exit 1", tail)


RATE_BODY = ('{"message":"API rate limit exceeded for installation ID 12345. If you reach out to GitHub Support '
             'for help, please include the request ID.","documentation_url":"https://docs.github.com/rest/overview/'
             'rate-limits-for-the-rest-api","status":"403"}')
RATE_ERR = "gh: API rate limit exceeded for installation ID 12345. (HTTP 403)"
SHAS = [f"{i:x}" * 40 for i in range(1, 6)]
HEAD_SHA = "f" * 40
BEFORE_SHA = "e" * 40

# A stub `gh`: logs each call, then answers per GH_STUB (compare=ok|rate, pulls=ok|rate|none).
GH_STUB = r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
case "$1 $2" in
  "label create") exit 0 ;;
esac
path="$2"
case "$path" in
  */compare/*)
    if [ "$STUB_COMPARE" = rate ]; then echo "$STUB_RATE_BODY"; echo "$STUB_RATE_ERR" >&2; exit 1; fi
    printf '%s\n' $STUB_SHAS; exit 0 ;;
  */commits/*/pulls)
    if [ "$STUB_PULLS" = rate ]; then echo "$STUB_RATE_BODY"; echo "$STUB_RATE_ERR" >&2; exit 1; fi
    if [ "$STUB_PULLS" = ok ]; then echo "7 $STUB_HEAD someone"; fi
    exit 0 ;;
esac
exit 0
'''

RED_CHECKS_STUB = '''import os, sys
open(os.environ["STUB_LOG"], "a").write("red-checks " + " ".join(sys.argv[1:]) + "\\n")
print("[]")
'''


def merged_unverified_script() -> str:
    doc = yaml.safe_load(WORKFLOW.read_text())
    for step in doc["jobs"]["merged-unverified"]["steps"]:
        if step.get("name", "").startswith("Record merges whose marked checks were not green"):
            return step["run"]
    raise AssertionError("no merged-unverified record step")


class MergedUnverifiedSpendsNoSpentHour(unittest.TestCase):
    """2026-12-11: a rate-limited compare's error body became the commit list (commits/rate/pulls, ...)."""

    def run_step(self, compare: str, pulls: str):
        import os
        import subprocess
        import tempfile

        tmp = Path(tempfile.mkdtemp())
        (tmp / "bin").mkdir()
        gh = tmp / "bin" / "gh"
        gh.write_text(GH_STUB)
        gh.chmod(0o755)
        (tmp / "scripts/ci").mkdir(parents=True)
        (tmp / "scripts/ci/pr_red_checks_comment.py").write_text(RED_CHECKS_STUB)
        log = tmp / "log"
        log.write_text("")
        env = {
            "PATH": f"{tmp / 'bin'}:{os.environ['PATH']}", "HOME": os.environ.get("HOME", str(tmp)), "STUB_LOG": str(log),
            "STUB_COMPARE": compare, "STUB_PULLS": pulls, "STUB_SHAS": " ".join(SHAS), "STUB_HEAD": HEAD_SHA,
            "STUB_RATE_BODY": RATE_BODY, "STUB_RATE_ERR": RATE_ERR, "GH_REPO": "manaflow-ai/cmux",
            "GITHUB_SHA": HEAD_SHA, "BEFORE": BEFORE_SHA, "RUN_URL": "https://example.invalid/run",
            "GITHUB_SERVER_URL": "https://github.com",
        }
        done = subprocess.run(["bash", "-c", merged_unverified_script()], cwd=tmp, env=env, capture_output=True,
                              text=True, timeout=60)
        calls = [line for line in log.read_text().splitlines() if line]
        pulls_calls = [c for c in calls if c.startswith("api ") and "/commits/" in c and c.split()[1].endswith("/pulls")]
        return done, calls, pulls_calls

    def test_a_refused_compare_reads_no_word_of_its_error_as_a_commit(self):
        done, calls, pulls_calls = self.run_step("rate", "none")
        self.assertEqual(done.returncode, 0, done.stderr)
        for call in pulls_calls:
            sha = call.split()[1].split("/commits/")[1].split("/")[0]
            self.assertRegex(sha, r"^[0-9a-f]{40}$", f"read a non-commit: {call}")
        # The compare's refusal is the hour spent: nothing more is read.
        self.assertEqual(pulls_calls, [])

    def test_the_first_refusal_ends_the_reads(self):
        done, calls, pulls_calls = self.run_step("ok", "rate")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(len(pulls_calls), 1, pulls_calls)

    def test_every_listed_commit_is_still_read_when_github_answers(self):
        done, calls, pulls_calls = self.run_step("ok", "ok")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([c.split()[1].split("/commits/")[1].split("/")[0] for c in pulls_calls], SHAS)
        self.assertEqual(sum(c.startswith("red-checks unverified") for c in calls), len(SHAS))


# A stub `gh` shaped like the runner's shim with the job token's hour held (API_CALL_LOG_RESERVE_FLOOR): every call
# but `gh api graphql` is refused with the shim's message. STUB_GRAPHQL=none|open|rate answers the issue read.
SHIM_HELD_STUB = r'''#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_LOG"
if [ "$1 $2" = "api graphql" ]; then
  case "$STUB_GRAPHQL" in
    rate) echo "gh: API rate limit exceeded for installation ID 12345. (HTTP 403)" >&2; exit 1 ;;
    open) printf '7\t%s\n' "$(printf 'body\n<!-- head-compile-culprit pr=9 login=someone -->\n' | base64 | tr -d '\n')"; exit 0 ;;
    *) exit 0 ;;
  esac
fi
echo "gh: API rate limit exceeded: this token's hour has 0 core calls left, held for NIGHTLY attest and publish until 1 (scripts/ci/api_call_log/gh, API_CALL_LOG_RESERVE_FLOOR=200)" >&2
exit 1
'''


class HeadCompileReportSpendsNoHeldHour(unittest.TestCase):
    """2026-12-12 18:58Z-12-13 02:02Z: 17 report jobs went red on the shim's hold of `gh issue list`, verdict in hand."""

    def run_report(self, verdict: str, graphql: str):
        import base64
        import os
        import subprocess
        import tempfile

        _, report = step_named(report_steps(), "Open, update or close the head's compile issue")
        tmp = Path(tempfile.mkdtemp())
        (tmp / "bin").mkdir()
        gh = tmp / "bin" / "gh"
        gh.write_text(SHIM_HELD_STUB)
        gh.chmod(0o755)
        log = tmp / "log"
        log.write_text("")
        env = {
            "PATH": f"{tmp / 'bin'}:{os.environ['PATH']}", "HOME": os.environ.get("HOME", str(tmp)),
            "STUB_LOG": str(log), "STUB_GRAPHQL": graphql, "GH_TOKEN": "x", "GH_REPO": "manaflow-ai/cmux",
            "VERDICT": verdict, "REPORT": base64.b64encode(b"does not compile").decode(), "PR": "9",
            "BASE": BEFORE_SHA, "HEAD_SHA": HEAD_SHA, "RUN_URL": "https://example.invalid/run",
            "GITHUB_SERVER_URL": "https://github.com", "GITHUB_RUN_ID": "1",
        }
        done = subprocess.run(["bash", "-c", report["run"]], cwd=tmp, env=env, capture_output=True, text=True,
                              timeout=60)
        calls = [line for line in log.read_text().splitlines() if line]
        return done, calls

    def test_a_pass_with_no_open_issue_spends_no_core_call(self):
        done, calls = self.run_report("pass", "none")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual([c for c in calls if not c.startswith("api graphql")], [])

    def test_a_refused_issue_read_never_turns_a_verdict_red(self):
        for verdict in ("pass", "fail"):
            with self.subTest(verdict=verdict):
                done, _ = self.run_report(verdict, "rate")
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertIn("::warning", done.stdout)

    def test_refused_issue_writes_never_turn_a_verdict_red(self):
        for verdict, graphql in (("pass", "open"), ("fail", "open"), ("fail", "none")):
            with self.subTest(verdict=verdict, graphql=graphql):
                done, calls = self.run_report(verdict, graphql)
                self.assertEqual(done.returncode, 0, done.stderr)
                self.assertTrue(any(c.startswith("issue ") for c in calls), calls)
                self.assertIn("::warning", done.stdout)

    def test_a_no_verdict_run_every_token_refused_is_still_red(self):
        done, calls = self.run_report("", "none")
        self.assertEqual(done.returncode, 1, done.stdout)
        self.assertEqual([c for c in calls if not c.startswith("run cancel")], [])


if __name__ == "__main__":
    unittest.main()
