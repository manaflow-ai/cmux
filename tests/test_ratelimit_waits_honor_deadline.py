#!/usr/bin/env python3
"""Detector: no sleep-until-reset loop that does not consult the job's deadline (JOB_END_EPOCH).

A GitHub rate-limit wait that sleeps toward the budget's reset without knowing when the runner kills the job
turns one refusal into a cancelled job with no verdict (11-29: gallery's comment post, cmux-rd release and
risk evidence each slept into their timeout-minutes). scripts/ci/job_deadline.py and job_deadline.sh are the
one deadline; gh_http.py, gh_budget_wait.sh and gh_app_token.sh honor it.

The rule, for every script under scripts/ and every workflow step:
- a script that reads a rate-limit reset (x-ratelimit-reset, rate_limit's core.reset, a ["reset"] field) and
  sleeps must consult the deadline: name JOB_END_EPOCH or job_deadline, or wait only through gh_http /
  gh_budget_wait;
- in a workflow, the same holds for each sleep within WINDOW lines after a reset read.
KNOWN_DEBT lists the waits not converted yet; it may only shrink (an entry that now passes fails, so it is
removed). Run: python3 tests/test_ratelimit_waits_honor_deadline.py
"""

from __future__ import annotations

import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
RESET = re.compile(r"x-ratelimit-reset|ratelimit[-_ ]?reset|\bcore\b.{0,30}\breset\b|\[[\"']reset[\"']\]"
                   r"|rate_?limit.{0,60}\breset\b|\breset\s*-\s*(?:now|\$\(date|time\.time|Date\.now)", re.I)
SLEEP = re.compile(r"\bsleep\b|time\.sleep|setTimeout|asyncio\.sleep|Start-Sleep")
CONSULT = re.compile(r"JOB_END_EPOCH|job_deadline|gh_http\b|gh_budget_wait")
CODE = (".py", ".sh", ".bash", ".ts", ".js", ".cjs", ".mjs")
WINDOW = 40
# Waits not converted yet, each with why it is left; shrink only.
KNOWN_DEBT: dict[str, str] = {
    ".github/workflows/cmux-next-fast-gates.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/cmux-next-ios-verify-auto.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/cmux-next-media.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/cmux-next-motion-frames.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/cmux-next.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/cmux-rd-release.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/cmux-tui-tree-request.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/nightly.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/pr-router.yml": "own bound; not on JOB_END_EPOCH yet",
    ".github/workflows/private-names.yml": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cas/web_ota_replay.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/app_ffi_rescue.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/auto_triage.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/base_red_excuse.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/cmux_next_same_tree_status.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/cmux_tui_artifacts_retry.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/ensure-gh-attestation.sh": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/github_quota_client.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/guard_attribution.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/ios_gate_screen_diff.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/ios_internal_builder.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/mobile_old_phones.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/nightly-steps/report-nightly-failure.cjs": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/nightly_interaction_latency.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/post_merge_batch.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/pr_runner_pool.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/pr_status.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/queue_janitor.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/risk_tier.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/ci/webviews_test_history.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/cas-replay-web.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/claude-login-pool.ts": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/cloud-journey-fake.ts": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/cloud-journey.ts": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/dispatch-app-ffi-repin.sh": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/hot-verify-ci.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/hybrid_ref_capture.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/idea-ledger-nightly.sh": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/perf-cron.py": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/pin-cmux-tui.sh": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/publish-app-ffi-repin.sh": "own bound; not on JOB_END_EPOCH yet",
    "scripts/cmux-next/release/prod-promote.ts": "own bound; not on JOB_END_EPOCH yet",
}


def _comment(line: str) -> bool:
    return line.lstrip().startswith(("#", "//", "*", '"""'))


def files() -> list[str]:
    out = subprocess.run(["git", "ls-files", "scripts", ".github/workflows"], cwd=ROOT, capture_output=True,
                         text=True, check=True).stdout.split()
    keep = []
    for f in out:
        name = f.rsplit("/", 1)[-1]
        if "/tests/" in f or "/test/" in f or name.startswith("test_") or ".test." in name:
            continue
        if f.startswith(".github/workflows/") and f.endswith((".yml", ".yaml")):
            keep.append(f)
        elif f.endswith(CODE) or ("." not in name and f.startswith("scripts/")):
            keep.append(f)
    return keep


def violations(path: str, text: str) -> list[int]:
    """Line numbers (1-based) of sleeps toward a reset that do not consult the job's deadline."""
    lines = text.splitlines()
    resets = [i for i, line in enumerate(lines) if RESET.search(line) and not _comment(line)]
    if not resets:
        return []
    sleeps = [i for i, line in enumerate(lines) if SLEEP.search(line) and not _comment(line)]
    if path.startswith(".github/workflows/"):
        bad = []
        for s in sleeps:
            near = [r for r in resets if 0 <= s - r <= WINDOW]
            if near and not CONSULT.search("\n".join(lines[max(0, near[0] - WINDOW):s + 10])):
                bad.append(s + 1)
        return bad
    if not sleeps or CONSULT.search(text):
        return []
    return [sleeps[0] + 1]


def scan() -> dict[str, list[int]]:
    found = {}
    for f in files():
        try:
            text = (ROOT / f).read_text(errors="ignore")
        except OSError:
            continue
        bad = violations(f, text)
        if bad:
            found[f] = bad
    return found


class RateLimitWaitsHonorTheJobDeadline(unittest.TestCase):
    def test_no_new_sleep_until_reset_ignores_the_deadline(self) -> None:
        new = {f: lines for f, lines in scan().items() if f not in KNOWN_DEBT}
        self.assertEqual(new, {}, "a rate-limit wait sleeps toward the reset without the job's deadline: check "
                         "scripts/ci/job_deadline.py fits() / job_deadline.sh job_deadline_fits first, or wait "
                         "through gh_http / gh_budget_wait (line numbers shown)")

    def test_known_debt_only_shrinks(self) -> None:
        found = scan()
        fixed = sorted(f for f in KNOWN_DEBT if f not in found)
        self.assertEqual(fixed, [], "these waits now consult the deadline: remove them from KNOWN_DEBT")

    def test_the_detector_sees_a_bare_reset_sleep(self) -> None:
        bare = 'reset="$(gh api rate_limit --jq .resources.core.reset)"\nsleep "$((reset - $(date +%s)))"\n'
        self.assertEqual(violations("scripts/x.sh", bare), [2])
        self.assertEqual(violations(".github/workflows/x.yml", bare), [2])
        guarded = bare.replace("sleep", 'job_deadline_fits "$w" "x" "$reset" || exit 1\nsleep')
        self.assertEqual(violations("scripts/x.sh", guarded), [])
        self.assertEqual(violations(".github/workflows/x.yml", guarded), [])
        py = "wait = int(h['x-ratelimit-reset']) - time.time()\ntime.sleep(wait)\n"
        self.assertEqual(violations("scripts/x.py", py), [2])
        self.assertEqual(violations("scripts/x.py", "import job_deadline\n" + py), [])


class SharedDeadline(unittest.TestCase):
    def test_earliest_deadline_wins_and_fits_names_the_reset(self) -> None:
        import sys
        sys.path.insert(0, str(ROOT / "scripts" / "ci"))
        import job_deadline
        env = {"JOB_END_EPOCH": "2000", "GH_HTTP_DEADLINE_AT": "1500", "RUNNER_TEMP": "/nonexistent"}
        self.assertEqual(job_deadline.end_epoch(env), 1500)
        logged: list[str] = []
        self.assertTrue(job_deadline.fits(100, "x", now=lambda: 1000, env=env, log=logged.append))
        self.assertFalse(job_deadline.fits(900, "gh api y", reset_at=1900, now=lambda: 1000, env=env,
                                           log=logged.append))
        self.assertEqual(len(logged), 1)
        self.assertIn("::error title=GitHub rate limit::gh api y: rate-limited until", logged[0])
        self.assertTrue(job_deadline.fits(99999, now=lambda: 1000, env={"RUNNER_TEMP": "/nonexistent"}))

    def test_shell_twin_agrees(self) -> None:
        import os
        import time
        env = dict(os.environ, JOB_END_EPOCH=str(int(time.time()) + 200), RUNNER_TEMP="/nonexistent")
        env.pop("GH_HTTP_DEADLINE_AT", None)
        run = lambda want: subprocess.run(["bash", "-c", f'source scripts/ci/job_deadline.sh; job_deadline_fits {want} "gh api z"'],
                                          cwd=ROOT, env=env, capture_output=True, text=True)
        self.assertEqual(run(10).returncode, 0)
        bad = run(500)
        self.assertEqual(bad.returncode, 1)
        self.assertIn("::error title=GitHub rate limit::gh api z: rate-limited until", bad.stderr)


if __name__ == "__main__":
    unittest.main()
