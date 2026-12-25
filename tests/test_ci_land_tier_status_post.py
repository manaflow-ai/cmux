#!/usr/bin/env python3
"""The pr router's cmux/land-tier post survives a spent GITHUB_TOKEN budget.

The router posts `cmux/land-tier` (pending on the cheap tier, success once the full tier runs). It used to post on the
job's GITHUB_TOKEN alone, under continue-on-error: when the repository's token budget was spent ("API rate limit
exceeded for installation", run 45657671903, 2026-11-25 16:47Z), the run read green, the status stayed the cheap
tier's `pending` at a head the full tier had run on, and land-judge waited on it as a running check: 29 of the 119 cmux
lands waiting on running checks at 17:50Z waited on that status alone.

Now it posts on the cmux-bot App's token first (minted with statuses: write, as cmux-next.yml's same-tree statuses
are), tries pool tokens and the job token, retries transient errors, and when none got through says so in an ::error and the step's
`unposted` output. A warning was not enough: cmux#57743 kept the cheap tier's `pending` for 6 h (2026-11-26) while four
router runs computed `success` and none was posted ("Description is too long", then "API rate limit exceeded"), each
run green. The `land tier status post` job waits once for a nearby quota reset (at most one minute),
retries transient failures briefly, and goes red when it still cannot post. Past that wait with every token
rate-limited (and only then) it ends green with a ::warning:: (LAND_STATUS_LIMIT_GREEN): that red was a false red a
rerun turned green, 10 of 34 cmux false reds 2026-11-29 00:45-04:45Z (job 141205394949), and land-judge reads this job
having run with no cmux/land-tier at the head as gated (leo-workspace land_judge/rules/land_tier.py CMUX_POSTER).

Run: python3 tests/test_ci_land_tier_status_post.py
"""

from __future__ import annotations

import os
import stat
import subprocess
import copy
import functools
import tempfile
import unittest
from pathlib import Path

import yaml

_YAML_SAFE_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)


def _safe_load_yaml(stream):
    return yaml.load(stream, Loader=_YAML_SAFE_LOADER)


ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/pr-router.yml"


@functools.lru_cache(maxsize=1)
def _workflow_doc() -> dict:
    return _safe_load_yaml(WORKFLOW.read_text())


FAKE_GH = """#!/bin/sh
echo "$GH_TOKEN $*" >> "$CALLS"
if [ "$2" = rate_limit ]; then
  case "$GH_TOKEN" in
    app) echo "$APP_RESET_AT";;
    *) echo "$RESET_AT";;
  esac
  exit 0
fi
case "$*" in *"/commits/"*"/statuses"*)
  echo "${CURRENT_STATE:-}"; exit 0;;
esac
case " $DEAD_TOKENS " in *" $GH_TOKEN "*)
  echo "gh: Bad credentials (HTTP 401)" >&2; exit 1;;
esac
case " $DENY_TOKENS " in *" $GH_TOKEN "*)
  echo "gh: Resource not accessible by integration (HTTP 403)" >&2; exit 1;;
esac
if [ "$RECOVER_AFTER_SLEEP" = 1 ] && [ -s "$SLEEPS" ]; then exit 0; fi
case " $FAIL_TOKENS " in *" $GH_TOKEN "*)
  echo "$FAIL_MESSAGE" >&2; exit 1;;
esac
exit 0
"""


def route_steps() -> list[dict]:
    return copy.deepcopy(_workflow_doc()["jobs"]["route"]["steps"])


def step(name: str) -> dict:
    found = [s for s in route_steps() if s.get("name") == name]
    assert found, f"pr-router.yml's route job has no step {name!r}"
    return found[0]


class LandTierStatusPost(unittest.TestCase):
    def run_post(self, app_token: str, fail: str, state: str = "success", rounds: str = "",
                 script: str = "", pools: str = "", failure: str = "gh: API rate limit exceeded for installation.",
                 max_wait: str = "0", reset: str = "4600", app_reset: str = "", recover: bool = False,
                 deny: str = "", dead: str = "", limit_green: bool = False, desc: str = "",
                 current: str = "") -> tuple[int, list[str], str]:
        script = script or step("Post the land tier status")["run"]
        with tempfile.TemporaryDirectory() as tmp:
            for name, body in {
                "date": 'echo 1000\n',
                "sleep": 'echo "$1" >> "$SLEEPS"\n',
            }.items():
                stub = Path(tmp, name)
                stub.write_text("#!/bin/sh\n" + body)
                stub.chmod(stub.stat().st_mode | stat.S_IEXEC)
            gh = Path(tmp, "gh")
            gh.write_text(FAKE_GH)
            gh.chmod(gh.stat().st_mode | stat.S_IEXEC)
            calls = Path(tmp, "calls")
            env = {"PATH": f"{tmp}:{os.environ['PATH']}", "CALLS": str(calls), "FAIL_TOKENS": fail,
                   "APP_TOKEN": app_token, "JOB_TOKEN": "job", "REPO": "manaflow-ai/cmux", "SHA": "a" * 40,
                   "STATE": state, "RUN_URL": "https://example.invalid/run", "LAND_STATUS_RETRY_S": "0",
                   "GITHUB_RUN_ID": "123", "GITHUB_OUTPUT": str(Path(tmp, "output")), "POOL_TOKENS": pools,
                   "FAIL_MESSAGE": failure, "LAND_STATUS_MAX_WAIT_S": max_wait, "RESET_AT": reset,  # short knob: 0 or a case's value: the wait for a fake quota reset; the fake gh answers at once
                   "APP_RESET_AT": app_reset or reset, "RECOVER_AFTER_SLEEP": "1" if recover else "0",
                   "SLEEPS": str(Path(tmp, "sleeps")), "DENY_TOKENS": deny, "DEAD_TOKENS": dead}
            if limit_green:
                env["LAND_STATUS_LIMIT_GREEN"] = "1"
            if desc:
                env["DESC"] = desc
            if current:
                env["CURRENT_STATE"] = current
            if rounds:
                env["LAND_STATUS_ROUNDS"] = rounds
            done = subprocess.run(["bash", "-e", "-c", script], env=env, capture_output=True, text=True, timeout=30)
            requests = calls.read_text().splitlines() if calls.exists() else []
            lines = [line for line in requests if "/statuses/" in line]
            self.probes = [line.split()[0] for line in requests if " api rate_limit " in line]
            sleeps = Path(tmp, "sleeps")
            self.sleeps = sleeps.read_text().splitlines() if sleeps.exists() else []
            output = Path(tmp, "output")
            self.output = output.read_text() if output.exists() else ""
        return done.returncode, lines, done.stdout + done.stderr

    def test_the_description_fits_githubs_140_character_limit(self) -> None:
        # the regression: run 45839458055 posted a 145-character success description; GitHub refused it on both
        # tokens ("Description is too long (maximum is 140 characters)") and cmux/land-tier stayed unposted
        for state in ("success", "pending"):
            code, calls, _ = self.run_post("app", fail="", state=state)
            self.assertEqual(code, 0)
            desc = calls[0].split("description=", 1)[1].rsplit(" -f target_url=", 1)[0]
            self.assertLessEqual(len(desc), 140, (state, desc))
            self.assertTrue(desc, state)

    def test_the_routers_reason_is_the_description(self) -> None:
        # pr_router.land_status_compile_free: a head with nothing to compile carries success and says why.
        reason = "Nothing here compiles (docs, plans, prose, measure or test scripts): no land tier"
        code, calls, out = self.run_post("app", fail="", state="success", desc=reason)
        self.assertEqual(code, 0, out)
        self.assertIn(f"description={reason}", calls[0])

    def test_a_pending_names_what_starts_the_land_tier(self) -> None:
        # cmux#77413 waited on a pending that named no next step.
        code, calls, out = self.run_post("app", fail="", state="pending")
        self.assertEqual(code, 0, out)
        self.assertIn("ready-to-land", calls[0])
        self.assertIn("cmux-ci merge", calls[0])
        # land-judge's land_tier.GATE_SAID reads this description to pulse ready-to-land on a labelled cheap head.
        self.assertRegex(calls[0], r"runs when\b.{0,120}?ready-to-land.{0,120}?\bis added\b")

    def test_a_pending_never_replaces_a_success_at_the_head(self) -> None:
        # cmux#75287: a slow earlier run's pending landed over the ready-to-land run's success (cmux#75247).
        code, calls, out = self.run_post("app", fail="", state="pending", current="success")
        self.assertEqual(code, 0, out)
        self.assertEqual(calls, [])
        self.assertIn("already success", out)
        code, calls, out = self.run_post("app", fail="", state="pending", current="pending")
        self.assertEqual(len(calls), 1, out)
        code, calls, out = self.run_post("app", fail="", state="success", current="success")
        self.assertEqual(len(calls), 1, out)

    def test_the_app_token_posts_first(self) -> None:
        code, calls, _ = self.run_post("app", fail="")
        self.assertEqual(code, 0)
        self.assertEqual(len(calls), 1)
        self.assertTrue(calls[0].startswith("app api repos/manaflow-ai/cmux/statuses/"), calls)
        self.assertIn("state=success", calls[0])
        self.assertIn("context=cmux/land-tier", calls[0])

    def test_a_spent_job_token_does_not_leave_the_status_unposted(self) -> None:
        # the regression: GITHUB_TOKEN refused for the installation's rate limit; the App's token posts it
        code, calls, _ = self.run_post("app", fail="job")
        self.assertEqual(code, 0)
        self.assertEqual([c.split()[0] for c in calls], ["app"])

    def test_a_refused_app_token_falls_back_to_the_job_token(self) -> None:
        code, calls, _ = self.run_post("app", fail="app")
        self.assertEqual(code, 0)
        self.assertEqual([c.split()[0] for c in calls], ["app", "job"])

    def test_no_app_token_posts_on_the_job_token(self) -> None:
        code, calls, _ = self.run_post("", fail="")
        self.assertEqual(code, 0)
        self.assertEqual([c.split()[0] for c in calls], ["job"])

    def test_both_rate_limited_fail_visibly_without_blind_retries(self) -> None:
        code, calls, said = self.run_post("app", fail="app job", state="pending")
        self.assertEqual(code, 1)
        self.assertEqual([c.split()[0] for c in calls], ["app", "job"])
        self.assertEqual(self.probes, ["app", "job"])
        self.assertEqual(self.sleeps, [])
        self.assertIn("::error::cmux/land-tier (pending) was not posted", said)
        self.assertNotIn("::warning::", said)
        self.assertIn("last: gh: API rate limit exceeded for installation.", said)
        self.assertIn("gh run rerun 123 --failed", said)
        self.assertEqual(self.output.strip(), "unposted=true")

    def test_a_post_that_gets_through_sets_no_unposted_output(self) -> None:
        code, _, _ = self.run_post("app", fail="")
        self.assertEqual(code, 0)
        self.assertEqual(self.output, "")

    def test_the_route_job_exports_the_unposted_flag(self) -> None:
        route = _workflow_doc()["jobs"]["route"]
        self.assertEqual(step("Post the land tier status").get("id"), "land-status-post")
        self.assertIn("steps.land-status-post.outputs.unposted", route["outputs"]["land_status_unposted"])
        self.assertIn("steps.route.outputs.land_status", route["outputs"]["land_status"])

    def test_an_unposted_status_gets_a_job_that_retries_and_goes_red(self) -> None:
        job = _workflow_doc()["jobs"]["land-tier-status"]
        self.assertEqual(job["needs"], ["route"])
        self.assertIn("needs.route.outputs.land_status_unposted == 'true'", job["if"])
        post = [s for s in job["steps"] if s.get("name") == "Post the land tier status"][0]
        self.assertFalse(post.get("continue-on-error"), "the retry job must go red when it cannot post")
        self.assertFalse(job.get("continue-on-error"))
        self.assertEqual(post["run"], step("Post the land tier status")["run"], "one script for both posts")
        self.assertIn("needs.route.outputs.land_status", post["env"]["STATE"])
        self.assertIn("needs.route.outputs.land_status_description", post["env"]["DESC"])
        rounds, wait = int(post["env"]["LAND_STATUS_ROUNDS"]), int(post["env"]["LAND_STATUS_RETRY_S"])
        max_wait = int(post["env"]["LAND_STATUS_MAX_WAIT_S"])
        self.assertGreaterEqual(rounds, 2, "transient failures get another attempt")
        self.assertGreater(wait, 0)
        self.assertLessEqual(wait * sum(range(1, rounds)), 60, "transient retries must stay short")
        self.assertGreater(max_wait, 0)
        self.assertLessEqual(max_wait, 600, "do not hold a runner for a distant quota reset")
        self.assertGreaterEqual(max_wait, 600, "an hourly reset up to 10 minutes away is waited out, not a false red")
        self.assertLessEqual(post["timeout-minutes"], job["timeout-minutes"] - 1)
        self.assertLess((max_wait + wait * sum(range(1, rounds))) / 60, post["timeout-minutes"])
        mint = [s for s in job["steps"] if s.get("name") == "Mint the land tier status token"][0]
        self.assertEqual(mint["with"]["permission-statuses"], "write")
        # the retry job runs the rounds it is given
        code, calls, said = self.run_post("app", fail="app job", rounds="4", script=post["run"],
                                          failure="gh: HTTP 502 Bad Gateway")
        self.assertEqual((code, len(calls)), (1, 8), said)
        self.assertEqual(self.probes, [], "only quota refusals need a reset-time probe")
        self.assertEqual(len(self.sleeps), 3)

    def test_the_earliest_near_reset_is_waited_for_once_and_can_recover(self) -> None:
        code, calls, said = self.run_post("app", "app job", max_wait="10", app_reset="1020", reset="1005",
                                          recover=True)
        self.assertEqual(code, 0, said)
        self.assertEqual([c.split()[0] for c in calls], ["app", "job", "app"])
        self.assertEqual(self.probes, ["app", "job"])
        self.assertEqual(self.sleeps, ["10"])  # earliest reset plus the five-second margin
        self.assertEqual(self.output, "")

    def test_a_reset_beyond_the_wait_budget_fails_without_sleeping(self) -> None:
        code, calls, said = self.run_post("app", "app job", max_wait="9", reset="1005")
        self.assertEqual(code, 1, said)
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.sleeps, [])
        self.assertEqual(self.output.strip(), "unposted=true")

    def test_a_reset_that_still_refuses_never_waits_twice(self) -> None:
        code, calls, said = self.run_post("app", "app job", max_wait="10", reset="1005")
        self.assertEqual(code, 1, said)
        self.assertEqual([c.split()[0] for c in calls], ["app", "job", "app", "job"])
        self.assertEqual(self.sleeps, ["10"])
        self.assertEqual(self.output.strip(), "unposted=true")

    def test_a_spent_budget_names_the_rerun_time(self) -> None:
        code, _, said = self.run_post("app", fail="app job", state="pending")
        self.assertEqual(code, 1)
        self.assertRegex(said, r"rerun after \S+: gh run rerun 123 --failed")

    def test_pool_tokens_without_permission_do_not_block_the_wait(self) -> None:
        # the regression: job 140277453358 (2026-11-27 02:34Z), cmux-bot and the job token rate limited, both pool
        # tokens "Resource not accessible by integration": the near-reset wait never ran
        code, calls, said = self.run_post("app", "app job", deny="pool1 pool2", pools="pool1 pool2",
                                          max_wait="10", reset="1005", recover=True)
        self.assertEqual(code, 0, said)
        self.assertEqual(self.sleeps, ["10"])
        self.assertEqual(self.probes, ["app", "job"])

    def test_only_permission_refusals_are_not_waited_on(self) -> None:
        code, _, said = self.run_post("app", fail="", deny="app job", max_wait="60", reset="1005")
        self.assertEqual(code, 1)
        self.assertEqual(self.probes, [])
        self.assertEqual([w for w in self.sleeps if w != "0"], [])  # round backoff only, no reset wait
        self.assertNotIn("rerun after", said)

    def job_post(self) -> dict:
        job = _workflow_doc()["jobs"]["land-tier-status"]
        return copy.deepcopy([s for s in job["steps"] if s.get("name") == "Post the land tier status"][0])

    def test_a_rate_limit_past_the_bound_ends_the_job_green_with_a_warning(self) -> None:
        # the false red: job 141205394949 (2026-11-29 02:51Z), every token rate limited, red; a rerun passed
        self.assertEqual(self.job_post()["env"].get("LAND_STATUS_LIMIT_GREEN"), "1")
        self.assertNotIn("LAND_STATUS_LIMIT_GREEN", step("Post the land tier status").get("env") or {})
        code, calls, said = self.run_post("app", fail="app job", state="pending", max_wait="9", reset="1005",
                                          limit_green=True)
        self.assertEqual(code, 0, said)
        self.assertEqual(len(calls), 2)
        self.assertEqual(self.sleeps, [])
        self.assertNotIn("::error::", said)
        self.assertIn("::warning::cmux/land-tier (pending) was not posted", said)
        self.assertRegex(said, r"rerun after \S+: gh run rerun 123 --failed")
        self.assertEqual(self.output.strip(), "unposted=true", "the route output still says unposted")

    def test_only_a_rate_limit_ends_green(self) -> None:
        for kw in ({"fail": "app job", "failure": "gh: HTTP 502 Bad Gateway"},  # transient, past its rounds
                   {"fail": "", "deny": "app job"},  # no token may post here
                   {"fail": "", "dead": "app job"},  # every credential dead
                   {"fail": "app job", "failure": "gh: Description is too long (HTTP 422)"}):
            with self.subTest(**kw):
                code, _, said = self.run_post("app", rounds="1", limit_green=True, **kw)
                self.assertEqual(code, 1, said)
                self.assertIn("::error::cmux/land-tier", said)
                self.assertNotIn("::warning::", said)

    def test_dead_pool_tokens_do_not_block_the_wait(self) -> None:
        # job 141205394949: both pool tokens answered "Bad credentials (HTTP 401)" while cmux-bot and the job token
        # were rate limited; counted as tried, they kept the near-reset wait (and the green ending) off
        code, calls, said = self.run_post("app", "app job", dead="pool1 pool2", pools="pool1 pool2",
                                          max_wait="10", reset="1005", recover=True)
        self.assertEqual(code, 0, said)
        self.assertEqual(self.sleeps, ["10"])
        self.assertEqual(self.probes, ["app", "job"])
        code, _, said = self.run_post("app", "app job", dead="pool1 pool2", pools="pool1 pool2",
                                      max_wait="9", reset="1005", limit_green=True)
        self.assertEqual(code, 0, said)
        self.assertIn("::warning::", said)

    def test_every_description_fits_githubs_140_characters(self) -> None:
        # GitHub refuses a longer one ("Description is too long (maximum is 140 characters)", run 45827285472).
        for state in ("success", "pending"):
            code, lines, out = self.run_post("app", "", state=state)
            self.assertEqual(code, 0, out)
            desc = lines[0].split("description=", 1)[1].split(" -f target_url=", 1)[0]
            self.assertLessEqual(len(desc), 140, desc)

    def test_a_spent_app_and_job_token_post_on_a_pool(self) -> None:
        # the regression: 2026-11-26 job 140020669492 slept 61 s through three rounds with cmux-bot and the job
        # token both refused for their spent hour, then left the status unposted
        code, calls, _ = self.run_post("app", fail="app job pool1", pools="pool1 pool2")
        self.assertEqual(code, 0)
        self.assertEqual([c.split()[0] for c in calls], ["app", "pool1", "pool2"])

    def test_an_empty_pool_says_so(self) -> None:
        # 2026-11-25 to 11-27 secrets.CI_POOL_TOKEN_1/2 were never set and POOL_TOKENS ran empty, unseen
        _, _, out = self.run_post("app", fail="")
        self.assertIn("::warning title=CI pool tokens::POOL_TOKENS is empty", out)
        _, _, out = self.run_post("app", fail="", pools="pool1 pool2")
        self.assertNotIn("CI pool tokens", out)

    def test_the_post_reads_the_pool_tokens(self) -> None:
        env = step("Post the land tier status")["env"]
        self.assertIn("secrets.CI_POOL_TOKEN_1", env["POOL_TOKENS"])
        self.assertIn("secrets.CI_POOL_TOKEN_2", env["POOL_TOKENS"])

    def test_the_router_shares_one_status_token_for_same_repo_heads_only(self) -> None:
        mints = [s for s in route_steps() if s.get("with", {}).get("permission-statuses") == "write"]
        self.assertEqual(len(mints), 1)
        mint, = mints
        self.assertTrue(str(mint["uses"]).startswith("actions/create-github-app-token@"))
        self.assertTrue(mint.get("continue-on-error"))
        self.assertIn("head.repo.full_name == github.repository", mint["if"])
        self.assertIn("vars.CMUX_BOT_APP_ID != ''", mint["if"])
        self.assertIn("(steps.route.outputs.land_status != '' || steps.route.outputs.ios_status != '' || "
                      "steps.route.outputs.ui_status != '')", mint["if"])
        token = "${{ steps." + mint["id"] + ".outputs.token }}"
        names = [s.get("name") for s in route_steps()]
        for name, env in (("Post the land tier status", "APP_TOKEN"),
                          ("Post the iOS fast verdict status", "TOKENS"),
                          ("Post the UI proof status", "TOKENS")):
            self.assertLess(names.index(mint["name"]), names.index(name))
            self.assertIn(token, step(name)["env"][env])


class LintRefusedHeadPostsRed(unittest.TestCase):
    """cmux#79035 (2026-12-11): the workflow start lint failed every router run at 4a1fee466346, the route never ran,
    and cmux/land-tier stayed the cheap tier's pending while land-judge waited. Before: no step posted on that path."""

    run_post = LandTierStatusPost.run_post
    STEP = "Post the land tier red when the workflow start lint refuses the head"

    def test_a_lint_refused_head_gets_a_red_land_tier(self) -> None:
        red = step(self.STEP)
        self.assertIn("failure()", red["if"])
        self.assertIn("steps.workflow-start-lint.outcome == 'failure'", red["if"])
        self.assertEqual(step("A change to a workflow adds no actionlint syntax finding")["id"], "workflow-start-lint")
        self.assertEqual(red["env"]["STATE"], "failure")
        self.assertLessEqual(len(red["env"]["DESC"]), 140)
        self.assertEqual(red["run"], step("Post the land tier status")["run"])

    def test_it_posts_failure_with_the_reason(self) -> None:
        red = step(self.STEP)
        code, calls, out = self.run_post("", fail="", state="failure", script=red["run"], desc=red["env"]["DESC"])
        self.assertEqual(code, 0, out)
        self.assertEqual(len(calls), 1, calls)
        self.assertIn("state=failure", calls[0])
        self.assertIn("workflow start lint", calls[0])


class CompileFreeLandTier(unittest.TestCase):
    """Leo, 2026-12-08: "Ok then we should make things obvious/not have it be needed when it won't need a compile".
    cmux#77413 (two scripts/measure files) waited on the cheap tier's pending with no job left to run."""

    @staticmethod
    def router():
        import sys
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import pr_router
        return pr_router

    @staticmethod
    def event() -> dict:
        return {"action": "synchronize", "pull_request": {"draft": False, "labels": [],
                "base": {"ref": "feat-cmux-next", "repo": {"full_name": "manaflow-ai/cmux"}},
                "head": {"repo": {"full_name": "manaflow-ai/cmux"}}}}

    def setUp(self) -> None:
        self.old = os.environ.pop("CI_LAND_COMPILE_FREE", None)

    def tearDown(self) -> None:
        os.environ.pop("CI_LAND_COMPILE_FREE", None)
        if self.old is not None:
            os.environ["CI_LAND_COMPILE_FREE"] = self.old

    def test_a_head_with_nothing_to_compile_carries_the_land_tier_at_once(self) -> None:
        free = self.router().land_status_compile_free
        for files in (["scripts/measure/ui-edit-rebuild.py", "scripts/measure/ui-edit-rebuild.sh"],
                      ["docs/ci/land-tier.md"], ["plans/x.md", "tests/test_x.py"]):
            with self.subTest(files=files):
                status, desc = free(self.event(), files, "pending")
                self.assertEqual(status, "success")
                self.assertIn("Nothing here compiles", desc)
                self.assertLessEqual(len(desc), 140)  # GitHub's status description cap

    def test_anything_a_build_reads_keeps_the_land_tier(self) -> None:
        free = self.router().land_status_compile_free
        for files in (["Sources/App.swift"], ["docs/a.md", "Sources/b.swift"], [".github/workflows/x.yml"],
                      ["scripts/ci/pr_router.py"], ["Packages/Foo/Tests/FooTests/a.swift"], ["web/app/page.tsx"],
                      [], None):
            with self.subTest(files=files):
                self.assertEqual(free(self.event(), files, "pending"), ("pending", ""))

    def test_it_never_changes_a_success_or_no_status_and_has_a_switch(self) -> None:
        free = self.router().land_status_compile_free
        self.assertEqual(free(self.event(), ["docs/a.md"], "success"), ("success", ""))
        self.assertEqual(free(self.event(), ["docs/a.md"], ""), ("", ""))
        os.environ["CI_LAND_COMPILE_FREE"] = "0"
        self.assertEqual(free(self.event(), ["docs/a.md"], "pending"), ("pending", ""))


if __name__ == "__main__":
    unittest.main()
