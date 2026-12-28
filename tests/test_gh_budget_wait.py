#!/usr/bin/env python3
"""scripts/ci/gh_budget_wait.sh: a rate-limited gh call waits for the reset and tries again.

The nightly's publish path calls gh on the shared installation budget; when another workflow
had spent it, a finished nightly failed on its next call (2026-10-26, run 40298250989). These
tests drive the wrapper against a fake gh, and check that nightly.yml installs it before the
gh calls of every job on the publish path, with room in timeout-minutes for the hour it may wait.
"""

from __future__ import annotations

import functools
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import multiprocessing
import threading
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402
from nightly_workflow_text import nightly_text  # noqa: E402  (moved nightly-steps bodies back inline)
from nightly_workflow_text import nightly_source  # noqa: E402  (nightly.yml with build-nightly-app put back)
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts" / "ci"))
import gh_expressions  # noqa: E402  (finds each ${{ }}: a regex cuts at a }} in a string)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "gh_budget_wait.sh"
NIGHTLY = ROOT / ".github" / "workflows" / "nightly.yml"


def _clone_yaml(value):
    t = type(value)
    if t is dict:
        return {k: _clone_yaml(v) for k, v in value.items()}
    if t is list:
        return [_clone_yaml(v) for v in value]
    return value


@functools.lru_cache(maxsize=8)
def _parse_yaml_text(text: str):
    import yaml  # noqa: PLC0415
    return yaml.load(text, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))


def _load_yaml_text(text: str):
    return _clone_yaml(_parse_yaml_text(text))

# The fake gh: `api rate_limit` reports an exhausted core budget that reset a moment ago (so a
# wait is the secondary-limit backoff, capped by GH_BUDGET_WAIT_MAX_SECONDS); any other call fails for
# the rate limit while REFUSALS has calls left, then prints its arguments and stdin.
FAKE_GH = r"""#!/bin/bash
state="$FAKE_STATE"
# `api -i PROBE`: the next planned answer in $state/probes, one per line as STATUS|HEADER;HEADER|BODY,
# printed as gh prints a response with its headers (and failing for a status that is not 2xx);
# a 404 once the plan is spent.
if [ "$1 $2" = "api -i" ]; then
  echo "probe $3" >> "$state/log"
  answer="$(head -n 1 "$state/probes" 2>/dev/null)"
  [ -n "$answer" ] && sed -i.bak 1d "$state/probes"
  [ -n "$answer" ] || answer='404||{"message":"Not Found"}'
  status="${answer%%|*}"; rest="${answer#*|}"; headers="${rest%%|*}"; body="${rest#*|}"
  printf 'HTTP/2.0 %s\r\n' "$status"
  [ -z "$headers" ] || printf '%s\r\n' "$headers" | tr ';' '\n'
  printf '\r\n%s\n' "$body"
  case "$status" in 2??) exit 0 ;; esac
  echo "gh: $(printf '%s' "$body" | sed 's/.*"message": *"\([^"]*\)".*/\1/') (HTTP $status)" >&2
  exit 1
fi
if [ "$1 $2" = "api rate_limit" ]; then
  echo "rate_limit" >> "$state/log"
  if [ "${4:-}" = ".resources.core.remaining" ]; then echo "${CORE_LEFT:-5000}"; else echo 0; fi
  exit 0
fi
# A call on the spare token (GH_TOKEN equal to $SPARE) has its own limit: never refused.
if [ -n "${SPARE:-}" ] && [ "${GH_TOKEN:-}" = "$SPARE" ]; then
  echo "spare call $*" >> "$state/log"
  # SPARE_DENY: a read-only pool asked to write answers for its permission, not its limit.
  if [ -n "${SPARE_DENY:-}" ]; then echo "$SPARE_DENY" >&2; exit 1; fi
  echo "ok $*"; exit 0
fi
echo "call $*" >> "$state/log"
left="$(cat "$state/refusals" 2>/dev/null || echo 0)"
if [ "$left" -gt 0 ]; then
  echo $((left - 1)) > "$state/refusals"
  echo "${FAKE_ERROR:-gh: API rate limit exceeded for installation.}" >&2
  exit 1
fi
if [ -n "${FAKE_FAIL:-}" ]; then echo "$FAKE_FAIL" >&2; exit 4; fi
echo "ok $*"
if [ -n "${READS_STDIN:-}" ]; then cat; fi
"""


class Harness:
    def __init__(self, refusals: int = 0, *, real_sleep: bool = False, **env: str) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        base = Path(self.tmp.name)
        self.state = base / "state"
        self.state.mkdir()
        (self.state / "refusals").write_text(str(refusals))
        real = base / "real"
        real.mkdir()
        fake = real / "gh"
        fake.write_text(FAKE_GH)
        fake.chmod(fake.stat().st_mode | stat.S_IEXEC)
        if not real_sleep:
            # Keep the actual wrapper and its budget ledger, but record requested delays
            # instead of waiting out the fake GitHub reset.
            sleep = real / "sleep"
            sleep.write_text('#!/bin/bash\necho "$1" >> "$FAKE_STATE/slept"\n')
            sleep.chmod(0o755)
        self.runner_temp = base / "runner-temp"
        self.runner_temp.mkdir()
        self.github_path = base / "github_path"
        self.env = {
            "PATH": f"{real}:/usr/bin:/bin",
            "RUNNER_TEMP": str(self.runner_temp),
            "GITHUB_PATH": str(self.github_path),
            "FAKE_STATE": str(self.state),
            "GH_BUDGET_WAIT_MAX_SECONDS": "2",
            **env,
        }
        installed = subprocess.run(["bash", str(SCRIPT), "--install"], env=self.env,
                                   capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        assert "wait through a rate limit" in installed.stdout, installed
        self.shim = Path(self.github_path.read_text().strip()) / "gh"

    def gh(self, *args: str, stdin: str | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run([str(self.shim), *args], env=self.env, input=stdin,
                              capture_output=True, text=True, timeout=30)

    def calls(self) -> list[str]:
        log = self.state / "log"
        return log.read_text().splitlines() if log.exists() else []

    def waited(self) -> int:
        ledger = self.runner_temp / "gh-budget-wait" / "waited"
        return int(ledger.read_text()) if ledger.exists() else 0


class WrapperTests(unittest.TestCase):
    def harness(self, refusals: int = 0, *, real_sleep: bool = False, **env: str) -> Harness:
        h = Harness(refusals, real_sleep=real_sleep, **env)
        self.addCleanup(h.tmp.cleanup)
        return h

    def test_install_points_the_wrapper_at_the_real_gh(self) -> None:
        h = self.harness()
        self.assertTrue(h.shim.is_file())
        self.assertIn(f"REAL_GH='{h.env['PATH'].split(':')[0]}/gh'", h.shim.read_text())
        self.assertEqual(h.gh("api", "repos/o/r").stdout, "ok api repos/o/r\n")
        self.assertEqual(h.calls(), ["call api repos/o/r"])

    def test_api_log_reserve_refusal_reaches_the_installed_retry_wrapper(self) -> None:
        h = self.harness()
        real = Path(h.env["PATH"].split(":")[0]) / "gh"
        real.write_text(r'''#!/bin/bash
if [ "$*" = "workflow run cmux-tui-artifacts.yml" ]; then
  echo "$GH_TOKEN" >> "$FAKE_STATE/dispatches"
  echo "dispatched"
elif [ "$1 $2" = "api rate_limit" ]; then
  if [ "$GH_TOKEN" = job ]; then left=0; else left=1000; fi
  printf '5000\t%s\t%s\n' "$left" "$(($(date +%s) + 60))"
fi
''')
        github_env = h.github_path.with_name("github_env")
        h.github_path.write_text("")
        env = {
            **h.env,
            "BASH_ENV": str(SCRIPT.parent / "api_call_log" / "env.sh"),
            "GITHUB_ENV": str(github_env),
            "RUNNER_OS": "macOS" if sys.platform == "darwin" else "Linux",
            "GH_TOKEN": "job",
            "GH_TOKEN_SPARES": "app",
        }
        subprocess.run(["bash", str(SCRIPT), "--install"], env=env, check=True,
                       capture_output=True, text=True, timeout=30)

        # The runner applies GITHUB_PATH and GITHUB_ENV before a fresh shell loads BASH_ENV again.
        env["PATH"] = f"{h.github_path.read_text().strip()}:{env['PATH']}"
        if github_env.exists():
            env.update(line.split("=", 1) for line in github_env.read_text().splitlines())
        result = subprocess.run(["bash", "-ec", "gh workflow run cmux-tui-artifacts.yml"],
                                env=env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "dispatched\n")
        self.assertEqual((h.state / "dispatches").read_text().splitlines(), ["app"])
        pending = h.runner_temp / "api-call-log" / "pending.log"
        audit = result.stderr + (pending.read_text() if pending.exists() else "")
        self.assertEqual(audit.count("job-token-reserve: gh-shim"), 1, audit)
        self.assertEqual(audit.count("GH workflow run [gh tok="), 2, audit)
        self.assertIn("gh-refused\t", audit)
        self.assertEqual(h.waited(), 0)

    def test_a_rate_limited_call_waits_and_succeeds(self) -> None:
        # Retain one real successful sleep/retry path alongside the logical schedule tests.
        h = self.harness(refusals=1, real_sleep=True, GH_BUDGET_WAIT_MAX_SECONDS="1")
        result = h.gh("release", "upload", "v1", "a.dmg")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(result.stdout, "ok release upload v1 a.dmg\n")
        self.assertIn("::notice title=GitHub API budget::gh release upload was refused", result.stderr)
        self.assertNotIn("rate limit exceeded", result.stderr)
        self.assertEqual(h.calls(), ["call release upload v1 a.dmg", "rate_limit", "call release upload v1 a.dmg"])
        self.assertEqual(h.waited(), 1)

    def fake_sleep(self, h: Harness) -> None:
        sleep = Path(h.env["PATH"].split(":")[0]) / "sleep"
        sleep.write_text('#!/bin/bash\necho "$1" >> "$FAKE_STATE/slept"\n')
        sleep.chmod(0o755)

    def test_install_with_job_minutes_records_the_job_deadline(self) -> None:
        h = self.harness()
        before = int(time.time())
        out = subprocess.run(["bash", str(SCRIPT), "--install", "--job-minutes", "10"], env=h.env,
                             capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        self.assertIn("10-minute limit", out.stdout)
        deadline = int((h.runner_temp / "gh-budget-wait" / "deadline").read_text())
        self.assertTrue(before + 600 <= deadline <= int(time.time()) + 600, deadline)

    def test_a_wait_stops_short_of_the_job_deadline(self) -> None:
        # Run 46225859760's gallery comment judged its check, then the post slept through a rate limit
        # into the job's 10-minute kill: a cancelled job instead of a failed call.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="3600", GH_BUDGET_WAIT_LEAVE_SECONDS="0")
        self.fake_sleep(h)
        h.env["JOB_END_EPOCH"] = str(int(time.time()) + 20)
        result = h.gh("api", "x")
        self.assertEqual(result.returncode, 0, result)
        slept = int((h.state / "slept").read_text())
        self.assertTrue(0 < slept <= 20, slept)

    def test_no_wait_runs_when_the_job_deadline_is_too_close(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="3600")
        self.fake_sleep(h)
        (h.runner_temp / "gh-budget-wait" / "deadline").write_text(str(int(time.time()) + 30))
        result = h.gh("api", "x")
        self.assertNotEqual(result.returncode, 0, result)
        self.assertFalse((h.state / "slept").exists())
        self.assertIn("::error title=GitHub rate limit::", result.stderr)
        self.assertIn("rate-limited until", result.stderr)
        self.assertEqual(h.waited(), 0)

    def test_gh_http_deadline_bounds_the_wait_too(self) -> None:
        # One job deadline: gh_http.py's GH_HTTP_DEADLINE_AT counts the same as JOB_END_EPOCH.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="3600")
        self.fake_sleep(h)
        h.env["GH_HTTP_DEADLINE_AT"] = str(int(time.time()) + 30)  # short knob: an absolute epoch 30 s ahead, the job deadline gh_http reads; the fake sleep only records waits
        result = h.gh("api", "x")
        self.assertNotEqual(result.returncode, 0, result)
        self.assertFalse((h.state / "slept").exists())

    def test_install_with_job_minutes_shares_job_end_epoch(self) -> None:
        h = self.harness()
        github_env = h.runner_temp / "github_env"
        h.env["GITHUB_ENV"] = str(github_env)
        subprocess.run(["bash", str(SCRIPT), "--install", "--job-minutes", "10"], env=h.env,
                       capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        line = [l for l in github_env.read_text().splitlines() if l.startswith("JOB_END_EPOCH=")]
        self.assertEqual(len(line), 1, github_env.read_text())
        self.assertEqual(line[0].split("=", 1)[1], (h.runner_temp / "gh-budget-wait" / "deadline").read_text().strip())

    def test_every_workflow_install_names_its_job_time_limit(self) -> None:
        # A wait with no idea of the job's timeout-minutes runs into it. nightly.yml's installs are shared
        # anchored steps across jobs of 75 minutes and more, so they keep the job total alone; nightly-build-app.yml
        # is build-nightly-app moved out of nightly.yml, with copies of those same steps.
        import yaml
        install = re.compile(r'gh_budget_wait\.sh"? --install\b(?P<rest>[^;\n]*)')
        seen = 0
        for path in sorted((ROOT / ".github" / "workflows").glob("*.yml")):
            if path.name in ("nightly.yml", "nightly-build-app.yml"):
                continue
            raw = path.read_text(encoding="utf-8")
            if "gh_budget_wait" not in raw and "\\" not in raw:
                continue
            jobs = yaml.load(raw, Loader=getattr(yaml, "CSafeLoader", yaml.SafeLoader))["jobs"]
            for name, job in jobs.items():
                for step in job.get("steps", []):
                    for match in install.finditer(step.get("run", "") or ""):
                        seen += 1
                        limit = job.get("timeout-minutes", 360)
                        where = f"{path.name} {name}"
                        if isinstance(limit, int):
                            self.assertIn(f"--job-minutes {limit}", match.group("rest"), where)
                        else:
                            self.assertIn('--job-minutes "$JOB_MINUTES"', match.group("rest"), where)
                            self.assertEqual(step.get("env", {}).get("JOB_MINUTES"), limit, where)
        self.assertGreaterEqual(seen, 14)

    def test_a_wait_prints_one_structured_marker_on_stderr_only(self) -> None:
        # ci-trace classifies waits by `CMUX-WAIT {json}` anywhere in a log line.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1")
        result = h.gh("release", "upload", "v1", "a.dmg")
        markers = [json.loads(m.group(1)) for m in re.finditer(r"CMUX-WAIT (\{.*\})", result.stderr)]
        self.assertEqual(markers, [{"on": "github-api-budget", "class": "quota", "bound_s": 1, "waited_s": 1}])
        self.assertNotIn("CMUX-WAIT", result.stdout)
        self.assertEqual(self.slept(h), ["1"], "the actual wait request must reach the fixture recorder")
        self.assertEqual(h.waited(), 1)
        # A caller merging stderr into stdout compares it exactly, so it gets no marker.
        out = subprocess.run(["bash", "-c", f'"{h.shim}" api x 2>&1'], env=h.env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.stdout, "ok api x\n")

    def test_a_secondary_limit_in_the_json_body_counts(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1",
                    FAKE_ERROR='{"message": "You have exceeded a secondary rate limit"}')
        self.assertEqual(h.gh("api", "x").returncode, 0)

    def test_a_caller_reading_stderr_with_stdout_gets_only_the_data(self) -> None:
        # nightly-next-legacy-requirement.sh and -recovery-lineage.sh compare `$(gh api ... 2>&1)` exactly.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1")
        summary = h.runner_temp / "summary.md"
        h.env["GITHUB_STEP_SUMMARY"] = str(summary)
        out = subprocess.run(["bash", "-c", f'x="$("{h.shim}" api x 2>&1)"; printf "%s" "$x"'],
                             env=h.env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.stdout, "ok api x")
        self.assertIn("GitHub API budget: gh api x was refused", summary.read_text())
        self.assertIn("gh api x was refused", (h.runner_temp / "gh-budget-wait" / "waits.log").read_text())

    def test_a_refusal_with_no_exhausted_budget_backs_off_exponentially(self) -> None:
        # GitHub's secondary limit sends no reset: 60, 120, 240, then 300 s per wait (sleep is faked).
        h = self.harness(refusals=5, GH_BUDGET_WAIT_MAX_SECONDS="3600")
        fake_sleep = Path(h.env["PATH"].split(":")[0]) / "sleep"
        fake_sleep.write_text('#!/bin/bash\necho "$1" >> "$FAKE_STATE/slept"\n')
        fake_sleep.chmod(0o755)
        result = h.gh("release", "upload", "v1", "a.dmg")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual((h.state / "slept").read_text().split(), ["60", "120", "240", "300", "300"])
        self.assertEqual(h.waited(), 1020)

    def test_a_refusal_moves_to_the_spare_token_at_once(self) -> None:
        # Run 43797999732's image roll dispatch: "HTTP 403: API rate limit exceeded for installation" on
        # github.token, whose budget every workflow shares; the cmux-bot App's token has its own.
        h = self.harness(refusals=3, GH_BUDGET_WAIT_MAX_SECONDS="0", GH_TOKEN="workflow", SPARE="bot",
                         GH_TOKEN_SPARE="bot")
        result = h.gh("workflow", "run", "cloud-vm-image-roll.yml")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call workflow run cloud-vm-image-roll.yml",
                                     "spare call workflow run cloud-vm-image-roll.yml"])
        self.assertIn("the next try goes out on GH_TOKEN_SPARE now", result.stderr)
        self.assertEqual(h.waited(), 0)

    def test_a_refused_spare_moves_to_the_next_pool_before_any_wait(self) -> None:
        # Run 45060092627 (2026-11-22 19:22Z): the hot verify dispatch's github.token hour read 0 left and the job
        # failed. Each App installation has its own hour, so a refused pool hands the call to the next one.
        h = self.harness(refusals=3, GH_BUDGET_WAIT_MAX_SECONDS="0", GH_TOKEN="workflow", SPARE="pool3",
                         GH_TOKEN_SPARE="bot", GH_TOKEN_SPARES="pool3 pool4")
        result = h.gh("workflow", "run", "cmux-next-hot-verify.yml")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call workflow run cmux-next-hot-verify.yml",
                                     "call workflow run cmux-next-hot-verify.yml",
                                     "spare call workflow run cmux-next-hot-verify.yml"])
        self.assertIn("the next try goes out on GH_TOKEN_SPARES pool 2 now", result.stderr)
        self.assertEqual(h.waited(), 0)

    def test_a_spare_denied_for_permission_hands_the_call_back_to_its_own_token(self) -> None:
        # Leo (c-bedbdb1917): "YOU CANNOT HAVE A SINGLE LANE THAT IS UNRELIABLE FOR NIGHTLIES." The nightly jobs
        # now carry the read-only CI pool tokens as spares; a write (a cancel, a release upload) refused on
        # github.token's hour must not fail on a pool that cannot write: it goes back and waits as before.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1", GH_TOKEN="workflow", SPARE="pool1",
                         GH_TOKEN_SPARES="pool1",
                         SPARE_DENY="gh: Resource not accessible by integration (HTTP 403)")
        result = h.gh("release", "upload", "nightly", "x.zip")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call release upload nightly x.zip", "spare call release upload nightly x.zip",
                                     "rate_limit", "call release upload nightly x.zip"])
        self.assertIn("goes back to its own token", result.stderr)
        self.assertEqual(h.waited(), 1)

    def test_every_nightly_next_gh_job_has_a_second_token(self) -> None:
        # Leo (c-bedbdb1917): "YOU CANNOT HAVE A SINGLE LANE THAT IS UNRELIABLE FOR NIGHTLIES." Each job on
        # nightly-next's path whose gh calls ran on github.token alone carries the CI pools' own hours.
        jobs = _load_yaml_text(nightly_source())["jobs"]
        for name in ("resolve-nightly-cmux-tui-client", "published-build"):
            spares = jobs[name].get("env", {}).get("GH_TOKEN_SPARES", "")
            self.assertIn("secrets.CI_POOL_TOKEN_1", spares, name)
            self.assertIn("secrets.CI_POOL_TOKEN_2", spares, name)
        # nightly-next-one signs, so no secret sits in its job env (the keychain guard): each step whose gh
        # runs on github.token before its App token (the leave step) carries the spares itself.
        token_steps = [step for step in jobs["nightly-next-one"]["steps"]
                       if step.get("name") == "Leave the push slot to a newer nightly-next push"]
        self.assertEqual(len(token_steps), 1)
        for step in token_steps:
            spares = step["env"].get("GH_TOKEN_SPARES", "")
            self.assertIn("secrets.CI_POOL_TOKEN_1", spares, step.get("name"))
            self.assertIn("secrets.CI_POOL_TOKEN_2", spares, step.get("name"))

    def test_a_denied_call_on_its_own_token_still_fails_at_once(self) -> None:
        h = self.harness(refusals=0, GH_TOKEN="workflow", FAKE_FAIL="gh: Not Found (HTTP 404)")
        result = h.gh("api", "repos/x/y")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(h.calls(), ["call api repos/x/y"])

    def test_every_pool_refused_waits_then_rotates_again(self) -> None:
        h = self.harness(refusals=3, GH_BUDGET_WAIT_MAX_SECONDS="1", GH_TOKEN="workflow", GH_TOKEN_SPARE="bot",
                         GH_TOKEN_SPARES="pool3")
        result = h.gh("api", "x")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call api x", "call api x", "call api x", "rate_limit", "call api x"])
        self.assertEqual(h.waited(), 1)

    def test_the_hot_verify_dispatch_goes_out_with_a_spare_pool(self) -> None:
        # The dispatch is the plan job's last step since #51558 (the hand-off job is gone).
        text = (ROOT / ".github" / "workflows" / "cmux-next-hot-verify.yml").read_text()
        hand_off = text[text.index("  plan:\n"):text.index("\n  target:\n")]
        self.assertIn("bash scripts/ci/gh_budget_wait.sh --install", hand_off)
        self.assertIn("GH_TOKEN_SPARE: ${{ steps.cmux-bot-token.outputs.token }}", hand_off)
        self.assertIn("continue-on-error: true", hand_off)
        wait = int(re.search(r"GH_BUDGET_WAIT_MAX_SECONDS: (\d+)", hand_off).group(1))
        timeout = int(re.search(r"timeout-minutes: (\d+)", hand_off).group(1))
        # The look is advisory: past 2 minutes of rate limit the head's look is skipped, not waited out on a runner
        # (about 50 runs slept 1,400 s on 11-24; a merged PR gets its receipt at its merge commit).
        self.assertLessEqual(wait, 120, "a rate limit past 2 minutes skips this head's look")
        self.assertGreater(timeout * 60, wait, "the job must outlive its longest wait")

    def test_a_refused_spare_token_waits_as_before(self) -> None:
        h = self.harness(refusals=2, GH_BUDGET_WAIT_MAX_SECONDS="1", GH_TOKEN="workflow", GH_TOKEN_SPARE="bot")
        result = h.gh("api", "x")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call api x", "call api x", "rate_limit", "call api x"])
        self.assertEqual(h.waited(), 1)

    def test_no_spare_token_waits_as_before(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1", GH_TOKEN="workflow", GH_TOKEN_SPARE="")
        self.assertEqual(h.gh("api", "x").returncode, 0)
        self.assertEqual(h.calls(), ["call api x", "rate_limit", "call api x"])

    def test_every_rate_refusal_writes_one_counted_line(self) -> None:
        # 2026-11-29: refused calls an hour were only inferred; one gh-refused line per refused try counts them.
        h = self.harness(refusals=2, GH_BUDGET_WAIT_MAX_SECONDS="3", GH_TOKEN="ghs_example",
                         GITHUB_WORKFLOW="Risk tier", GITHUB_JOB="label",
                         FAKE_ERROR="gh: You have exceeded a secondary rate limit (HTTP 403)")
        result = h.gh("api", "repos/o/r/pulls/1/files")  # refused twice; the job's 3 s of waiting is spent by then
        lines = [line.split("\t") for line in result.stderr.splitlines() if line.startswith("gh-refused\t")]
        self.assertEqual(len(lines), 2, result.stderr)
        self.assertEqual([f[2:6] for f in lines], [["Risk tier", "label", "403", "secondary"]] * 2)
        self.assertTrue(lines[0][6].startswith("gh api repos/o/r/pulls/1/files [gh tok="), lines[0])
        self.assertNotIn("ghs_example", result.stderr)
        self.assertEqual(len((h.runner_temp / "gh-budget-wait" / "refused.log").read_text().splitlines()), 2)


    def test_a_429_counts(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1", FAKE_ERROR="HTTP 429: Too Many Requests")
        self.assertEqual(h.gh("api", "x").returncode, 0)

    def test_a_request_that_never_reached_github_is_tried_again(self) -> None:
        # Run 44154643146: wake-nightly-next-tick's `gh workflow run` and retry-nightly-next's died on
        # one "net/http: TLS handshake timeout", and nothing restarted the nightly loop. A request
        # that failed before it was sent did nothing on GitHub's side, so a dispatch is safe to retry.
        for error in ('Get "https://api.github.com/repos/o/r/actions/workflows/nightly.yml": '
                      "net/http: TLS handshake timeout",
                      'Post "https://api.github.com/graphql": dial tcp 140.82.112.6:443: i/o timeout',
                      'Get "https://api.github.com/x": dial tcp: lookup api.github.com: no such host'):
            with self.subTest(error=error):
                h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1", FAKE_ERROR=error)
                result = h.gh("workflow", "run", "nightly-next-tick.yml")
                self.assertEqual(result.returncode, 0, result)
                self.assertEqual(h.calls(), ["call workflow run nightly-next-tick.yml"] * 2)
                self.assertIn("did not reach GitHub", result.stderr)
                self.assertEqual(h.waited(), 1)

    def test_a_dispatch_github_failed_with_a_5xx_is_tried_again(self) -> None:
        # Run 45776501690: wake-nightly-next-tick moved to the spare pool, then GitHub answered
        # "could not create workflow dispatch event: HTTP 500" and the job failed. GitHub created
        # no dispatch, so the same call is tried again after the unsent backoff.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1",
                         FAKE_ERROR="could not create workflow dispatch event: HTTP 500: Failed to run workflow dispatch")
        result = h.gh("workflow", "run", "nightly-next-tick.yml")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call workflow run nightly-next-tick.yml"] * 2)
        self.assertEqual(h.waited(), 1)

    def test_a_dispatch_github_could_not_read_the_workflow_for_is_tried_again(self) -> None:
        # Run 45798252585: dispatch-published-in got "HTTP 422 ... twirp error resource_exhausted: gitmon refuses
        # to schedule us"; GitHub never read the workflow file, so nothing ran and the same call is tried again.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1",
                         FAKE_ERROR="could not create workflow dispatch event: HTTP 422: Invalid Argument - failed to parse "
                                    "workflow: failed to fetch workflow: getting blob contents: twirp error resource_exhausted: "
                                    "gitmon refuses to schedule us: fail-fast:network")
        result = h.gh("workflow", "run", "nightly.yml")
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call workflow run nightly.yml"] * 2)

    def test_another_422_is_not_tried_again(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1",
                         FAKE_ERROR="could not create workflow dispatch event: HTTP 422: Unexpected inputs provided")
        result = h.gh("workflow", "run", "nightly.yml")
        self.assertNotEqual(result.returncode, 0, result)
        self.assertEqual(h.calls(), ["call workflow run nightly.yml"])

    def test_a_request_that_may_have_reached_github_is_not_tried_again(self) -> None:
        # A reset or timeout after the request went out may have dispatched it already.
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1",
                         FAKE_ERROR='Post "https://api.github.com/x": read tcp 10.0.0.2:5->1.2.3.4:443: read: connection reset by peer')
        self.assertEqual(h.gh("workflow", "run", "x.yml").returncode, 1)
        self.assertEqual(h.calls(), ["call workflow run x.yml"])

    def test_another_failure_is_not_retried(self) -> None:
        h = self.harness(FAKE_FAIL="HTTP 404: Not Found")
        result = h.gh("api", "repos/o/r/releases/tags/v9")
        self.assertEqual(result.returncode, 4)
        self.assertIn("HTTP 404", result.stderr)
        self.assertEqual(h.calls(), ["call api repos/o/r/releases/tags/v9"])
        self.assertEqual(h.waited(), 0)

    def test_the_job_total_bounds_every_wait(self) -> None:
        h = self.harness(refusals=5, GH_BUDGET_WAIT_MAX_SECONDS="1")
        result = h.gh("api", "x")
        self.assertEqual(result.returncode, 1)
        self.assertIn("rate limit exceeded", result.stderr)
        self.assertEqual(h.calls().count("call api x"), 2)  # one wait of the 1 s total, then no more
        self.assertEqual(h.waited(), 1)
        # A later call in the same job has nothing left to wait.
        (h.state / "refusals").write_text("1")
        self.assertEqual(h.gh("api", "y").returncode, 1)
        self.assertEqual(h.calls().count("call api y"), 1)

    def test_a_wait_is_counted_before_it_sleeps(self) -> None:
        # A caller's timeout can kill the wrapper mid-wait; the wait must already be in the ledger.
        h = self.harness(refusals=1, real_sleep=True, GH_BUDGET_WAIT_MAX_SECONDS="30")
        with self.assertRaises(subprocess.TimeoutExpired):
            subprocess.run([str(h.shim), "api", "repos/o/r"], env=h.env, capture_output=True,
                           text=True, timeout=0.8)
        self.assertEqual(h.waited(), 30)

    def test_an_unwritable_ledger_stops_the_wait(self) -> None:
        # A wait the ledger cannot record would be invisible to later steps: the refusal stands.
        if os.geteuid() == 0:
            self.skipTest("root writes through a read-only directory")
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="30")
        ledger_dir = h.runner_temp / "gh-budget-wait"
        ledger_dir.mkdir(exist_ok=True)
        ledger_dir.chmod(0o500)
        self.addCleanup(ledger_dir.chmod, 0o700)
        result = h.gh("api", "repos/o/r")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rate limit exceeded", result.stderr)
        self.assertEqual(h.calls().count("call api repos/o/r"), 1)

    def test_a_malformed_ledger_counts_as_spent(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="60")
        (h.runner_temp / "gh-budget-wait").mkdir(exist_ok=True)
        (h.runner_temp / "gh-budget-wait" / "waited").write_text("garbage")
        self.assertEqual(h.gh("api", "x").returncode, 1)
        self.assertEqual(h.calls().count("call api x"), 1)

    def test_attempts_are_bounded(self) -> None:
        h = self.harness(refusals=9, GH_BUDGET_WAIT_MAX_SECONDS="60", GH_BUDGET_WAIT_ATTEMPTS="2")
        (h.runner_temp / "gh-budget-wait").mkdir(exist_ok=True)
        (h.runner_temp / "gh-budget-wait" / "waited").write_text("59")  # one second left
        self.assertEqual(h.gh("api", "x").returncode, 1)
        self.assertEqual(h.calls().count("call api x"), 2)

    def test_stdin_is_replayed_only_for_a_call_that_reads_it(self) -> None:
        h = self.harness(refusals=1, GH_BUDGET_WAIT_MAX_SECONDS="1", READS_STDIN="1")
        result = h.gh("api", "x", "--input", "-", stdin='{"a": 1}')
        self.assertEqual(result.stdout, 'ok api x --input -\n{"a": 1}')
        # Without `-` the caller's stdin is left alone (a `while read` loop keeps its input).
        h = self.harness()
        script = f'printf "1\\n2\\n" | while read n; do "{h.shim}" api "x$n" >/dev/null; echo "got $n"; done'
        out = subprocess.run(["bash", "-c", script], env=h.env, capture_output=True, text=True, check=True, stdin=subprocess.DEVNULL)
        self.assertEqual(out.stdout, "got 1\ngot 2\n")

    def test_reserve_waits_only_under_the_margin(self) -> None:
        h = self.harness(CORE_LEFT="4000", GH_BUDGET_WAIT_MAX_SECONDS="1")
        subprocess.run([str(h.shim), "--reserve", "200"], env=h.env, check=True)
        self.assertEqual(h.waited(), 0)
        h = self.harness(CORE_LEFT="12", GH_BUDGET_WAIT_MAX_SECONDS="1")
        result = subprocess.run([str(h.shim), "--reserve", "200"], env=h.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0)
        self.assertIn("12 calls left, under 200", result.stderr)
        self.assertEqual(h.waited(), 1)

    def test_backoff_waits_by_try_and_never_fails(self) -> None:
        # An action's call (the attestation) is refused outside gh; --backoff TRY waits as a refused gh call's try would.
        h = self.harness(GH_BUDGET_WAIT_MAX_SECONDS="900")
        fake_sleep = Path(h.env["PATH"].split(":")[0]) / "sleep"
        fake_sleep.write_text('#!/bin/bash\necho "$1" >> "$FAKE_STATE/slept"\n')
        fake_sleep.chmod(0o755)
        for try_number in ("1", "2", "3"):
            result = subprocess.run([str(h.shim), "--backoff", try_number, "the attestation"], env=h.env,
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result)
            self.assertIn(f"the attestation failed (try {try_number})", result.stderr)
        self.assertEqual((h.state / "slept").read_text().split(), ["60", "120", "240"])
        self.assertEqual(h.waited(), 420)
        # The job total bounds it, and a spent total still exits 0 (the next try decides).
        result = subprocess.run([str(h.shim), "--backoff", "4"], env={**h.env, "GH_BUDGET_WAIT_MAX_SECONDS": "500"},
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual((h.state / "slept").read_text().split(), ["60", "120", "240", "80"])
        result = subprocess.run([str(h.shim), "--backoff", "5"], env={**h.env, "GH_BUDGET_WAIT_MAX_SECONDS": "500"},
                                capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result)
        self.assertEqual(h.waited(), 500)

    # --backoff-probe: the attestation's own response is hidden inside the action, so a read of the
    # attestations API with the same token stands in for it. Owner run 41017791425 (2026-10-30) was
    # refused at 07:14, 07:15, 07:17 and 07:21 while --backoff waited a fixed 60, 120 and 240 s, and
    # its tree was never published.
    NOW = 1700000000
    PROBE = "repos/o/r/attestations/sha256:" + "0" * 64
    PRIMARY = '{"message": "API rate limit exceeded for installation ID 1."}'

    def probing(self, probes: list[str], total: str = "3000") -> Harness:
        h = self.harness(GH_BUDGET_WAIT_MAX_SECONDS=total)
        fake_bin = Path(h.env["PATH"].split(":")[0])
        (fake_bin / "sleep").write_text('#!/bin/bash\necho "$1" >> "$FAKE_STATE/slept"\n')
        # A fixed clock, so a wait read from x-ratelimit-reset is exact.
        (fake_bin / "date").write_text(f'#!/bin/bash\nif [ "$*" = "+%s" ]; then echo {self.NOW}; else exec /bin/date "$@"; fi\n')
        for name in ("sleep", "date"):
            (fake_bin / name).chmod(0o755)
        (h.state / "probes").write_text("".join(f"{line}\n" for line in probes))
        return h

    def backoff_probe(self, h: Harness, try_number: str = "1") -> subprocess.CompletedProcess[str]:
        result = subprocess.run([str(h.shim), "--backoff-probe", try_number, self.PROBE, "the attestation"],
                                env=h.env, capture_output=True, text=True, timeout=30)
        self.assertEqual(result.returncode, 0, result)
        return result

    def slept(self, h: Harness) -> list[str]:
        path = h.state / "slept"
        return path.read_text().split() if path.exists() else []

    def test_backoff_probe_waits_for_the_reset_the_refusal_names(self) -> None:
        h = self.probing([f"403|X-RateLimit-Limit: 1000;X-RateLimit-Remaining: 0;X-RateLimit-Reset: {self.NOW + 640}|{self.PRIMARY}"])
        result = self.backoff_probe(h)
        self.assertEqual(self.slept(h), ["645"], "until the reset GitHub named, not a fixed 60 s")
        self.assertEqual(h.calls(), [f"probe {self.PROBE}", f"probe {self.PROBE}"])
        self.assertIn("the attestation failed (try 1), and GitHub refuses", result.stderr)
        self.assertIn("GitHub answers", result.stderr)

    def test_backoff_probe_keeps_waiting_while_the_limit_holds(self) -> None:
        # The 2026-10-30 replay: refused at every look for 11 minutes; the next try runs only once it answers.
        refused = f"403|X-RateLimit-Remaining: 0;X-RateLimit-Reset: {self.NOW + 300}|{self.PRIMARY}"
        h = self.probing([refused, refused, refused, '200||[]'])
        self.backoff_probe(h)
        self.assertEqual(self.slept(h), ["305", "305", "305"])
        self.assertEqual(h.calls().count(f"probe {self.PROBE}"), 4)
        self.assertEqual(h.waited(), 915, "past the old 15 minute total")

    def test_backoff_probe_takes_retry_after_and_a_429(self) -> None:
        h = self.probing(['429|Retry-After: 7|{"message": "Too Many Requests"}'])
        self.backoff_probe(h)
        self.assertEqual(self.slept(h), ["7"])
        h = self.probing(['403|Retry-After: 0|{"message": "You have exceeded a secondary rate limit"}'])
        self.backoff_probe(h)
        self.assertEqual(self.slept(h), ["5"], "a refusal that names no time is not read again at once")

    def test_backoff_probe_backs_off_by_round_for_a_secondary_limit(self) -> None:
        secondary = '403||{"message": "You have exceeded a secondary rate limit. Please wait a few minutes."}'
        h = self.probing([secondary, secondary])
        self.backoff_probe(h, "2")
        self.assertEqual(self.slept(h), ["120", "240"])

    def test_backoff_probe_answered_at_once_waits_as_backoff(self) -> None:
        # The read does not share the limit (or there is none): nothing names a reset, so --backoff's schedule.
        for answer in ('404||{"message": "Not Found"}', '200||[]',
                       '403||{"message": "Resource not accessible by integration"}', '500||{"message": "Server Error"}'):
            with self.subTest(answer=answer):
                h = self.probing([answer])
                result = self.backoff_probe(h, "2")
                self.assertEqual(self.slept(h), ["360"])
                self.assertEqual(h.calls(), [f"probe {self.PROBE}", "rate_limit"])
                self.assertIn("the attestation failed (try 2) and GitHub answers", result.stderr)
                self.assertIn("likely an outage", result.stderr)

    def test_backoff_probe_outage_schedule_outlasts_a_tlog_outage(self) -> None:
        # Run 48736278181 (2026-12-11): Sigstore's transparency log answered 500 to tries 2-4 while GitHub answered
        # the probe; 60/120/240 s gave up after 7 min. Now 180, 360, 720 s (21 min), capped at 900 s a try.
        answered = '404||{"message": "Not Found"}'
        h = self.probing([answered] * 4, total="3000")
        for try_number in ("1", "2", "3", "4"):
            self.backoff_probe(h, try_number)
        self.assertEqual(self.slept(h), ["180", "360", "720", "900"])
        # GH_BUDGET_OUTAGE_BACKOFF_SECONDS sets the first wait.
        h = self.probing([answered], total="3000")
        h.env["GH_BUDGET_OUTAGE_BACKOFF_SECONDS"] = "30"
        self.backoff_probe(h, "1")
        self.assertEqual(self.slept(h), ["30"])

    def test_backoff_probe_is_bounded_by_the_job_total_and_never_fails(self) -> None:
        held = f"403|X-RateLimit-Remaining: 0;X-RateLimit-Reset: {self.NOW + 3000}|{self.PRIMARY}"
        h = self.probing([held] * 5, total="100")
        self.backoff_probe(h)
        self.assertEqual(self.slept(h), ["100"])
        self.assertEqual(h.waited(), 100)
        # A later backoff in the same job has nothing left to wait, and still exits 0.
        self.backoff_probe(h, "2")
        self.assertEqual(self.slept(h), ["100"])

    def test_install_without_gh_is_a_warning(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            env = {"PATH": "/nonexistent", "RUNNER_TEMP": tmp, "GITHUB_PATH": f"{tmp}/p"}
            result = subprocess.run(["/bin/bash", str(SCRIPT), "--install"], env=env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            self.assertEqual(result.returncode, 0)
            self.assertIn("::warning", result.stdout)
            self.assertFalse(os.path.exists(f"{tmp}/p"))


# Jobs on the nightly publish path whose gh calls go through the wrapper.
PUBLISH_PATH = (
    "resolve-nightly-cmux-tui-client", "prepare-nightly-variant-primary", "prepare-nightly-variant",
    "find-nightly-next-recovery", "publish-nightly", "publish-nightly-next-github", "keep-published-dsyms",
    "republish-nightly-deltas", "published-in", "sign-release-notes",
    "publish-release-notes", "publish-nightly-reel", "build-nightly-app",
    # The dispatches: run 42726398544's dispatch failed on "HTTP 403: API rate limit exceeded for
    # installation" and nothing published for two hours (2026-11-10). A refused dispatch did nothing on
    # GitHub's side, so waiting and trying it again never starts a second run.
    "dispatch-published-in", "retry-nightly-next", "wake-nightly-next-tick",
    # The tail's first job: its one read of the publishing run failed on "API rate limit exceeded for
    # installation" in tail run 45925996466, and build 4592220755201 got no release notes (2026-11-27).
    "published-build",
)
# generate-nightly-deltas is off the publish path: it makes no GitHub call. build-nightly-deltas hands
# it the base DMGs it fetched (RFD 0217, docs/ci/nightly-workflow-notes/2026-12-15-signer-deltas-no-github-calls.md).
# A dispatch that must never wait through a rate limit, so its job is not on the publish path: nightly-next-one's
# tick ask right before notarization (docs/ci/nightly-workflow-notes.md#note-26). Waiting would hold the build; a
# missed ask costs at most the tick's 5-minute cron, and wake-nightly-next-tick asks again at the job's end.
DISPATCH_NEVER_WAITS = {
    "nightly-next-one": "Ask main's nightly-next tick at notarization",
    # The type-check hand-off (#49884) is best effort beside the nightly, never on its publish path.
    "fixit-handoff": "Dispatch fixit-handoff on feat-cmux-next",
}
INSTALL = re.compile(r"bash (\.publish-tooling/)?scripts/ci/gh_budget_wait\.sh --install")
# One-mini mode adds room for glaeda's capacity wait on the nightly mini (tests/test_nightly_mini_gate_timeouts.py);
# these guards hold the limit with the mode off, the smaller one.
ONE_MINI_TIMEOUT = re.compile(r"\$\{\{ vars\.CI_NIGHTLY_MINI != '' && \d+ \|\| (\d+) \}\}")


# One-mini mode first, then the job's own limit: `${{ vars.CI_NIGHTLY_MINI != '' && <cond> && N || <mode off> }}`
# (republish-nightly-deltas: the capacity wait on nightly-next only, then its by-track limit).
# The contents of one whole expression (gh_expressions finds it).
ONE_MINI_THEN = re.compile(r"vars\.CI_NIGHTLY_MINI != '' && [^|]+ && \d+ \|\| (.+)", re.DOTALL)


def mode_off_timeout(value: object) -> str:
    """A timeout-minutes value with one-mini mode off; a constant expression (`${{ 75 }}`) is its number."""
    one_mini = ONE_MINI_TIMEOUT.fullmatch(str(value))
    if one_mini:
        out = one_mini.group(1)
    else:
        whole = gh_expressions.STRIPPED.fullmatch(str(value))
        then = ONE_MINI_THEN.fullmatch(whole.group(1)) if whole else None
        out = f"${{{{ {then.group(1)} }}}}" if then else str(value)
    constant = re.fullmatch(r"\$\{\{\s*(\d+)\s*\}\}", out.strip())
    return constant.group(1) if constant else out


# A job timeout that differs on nightly-next: `${{ ... track == 'nightly-next' && NEXT || OTHER }}`.
NEXT_TIMEOUT = re.compile(r"\$\{\{ needs\.(?:decide|published-build)\.outputs\.track == 'nightly-next' && (\d+) \|\| (\d+) \}\}")
# Publish-path jobs whose nightly-next path makes no gh call (republish-nightly-deltas writes
# deltas and feed to R2), so their nightly-next timeout needs no room for the hour's wait.
NO_GH_ON_NIGHTLY_NEXT = ("republish-nightly-deltas",)

# Every workflow's github.token shares one hourly limit, and the fleet spends it. A publish-path step
# that reads GitHub on github.token alone fails when it runs out: sign runs 43129190893 and 43139032769
# failed their unsigned restore on HTTP 403 and no nightly published from 01:28 to 03:25 UTC
# (2026-11-12, Leo: "this is not a thing you can hold ci for anything for", "where is the prevention").
# A step has an App-token path when its token is `steps.<mint>.outputs.token || github.token` (the
# step names the App token first), or when its job installed gh_app_token.sh before it (gh goes out as
# the release App first).
TOKEN_KEYS = ("GH_TOKEN", "GITHUB_TOKEN", "token", "github-token")
SHARED_TOKEN = re.compile(r"github\.token|secrets\.GITHUB_TOKEN")
APP_TOKEN_FIRST = re.compile(r"steps\.[\w-]+\.outputs\.token\s*\|\|")
# (job, step name): the publish-path steps on github.token alone on 2026-11-12. A new one fails; give
# it an App-token path instead. Delete an entry when its step gets one.
SHARED_TOKEN_ONLY = {
    ("resolve-nightly-cmux-tui-client", "Validate the saved unsigned nightly source"),
    ("resolve-nightly-cmux-tui-client", "Build the tip while its tree publishes"),
    ("resolve-nightly-cmux-tui-client", "Resolve cmux-tui client commit"),
    ("resolve-nightly-cmux-tui-client", "Leave the build slot to a newer nightly-next push"),
    # Read-only run lookups on the one job's own github.token, no wait on its budget (the 2026-12-09 base entries).
    ("resolve-nightly-cmux-tui-client", "Choose the build commit"),
    ("build-nightly-app", "Shadow: compare with the golden Release compile"),
    # The tick wake after nightly-next-one, a workflow dispatch like retry-nightly-next's (which reads
    # github.token from its job env). The release App cannot dispatch (contents and workflows, not actions), so
    # github.token goes first and a refusal moves to cmux-bot and the CI pools (GH_TOKEN_SPARE, GH_TOKEN_SPARES)
    # at once: run 45562645699 slept 18.4 min here for github.token's reset (test_dispatches_move_to_app_pools).
    ("wake-nightly-next-tick", "Ask main's nightly-next tick"),
    # The loop's retry of a commit whose nightly-next-one left the slot before nightly-next moved: a workflow
    # dispatch like retry-nightly-next's, for the same reason (the release App cannot dispatch). Its nightly-next
    # read is git ls-remote.
    ("wake-nightly-next-tick", "Retry the commit that left the slot unless nightly-next moved"),
    # The post-publication dispatch, the same way: github.token first, then cmux-bot and the CI pools at once
    # (run 45562645699 slept 12.9 min here).
    ("dispatch-published-in", "Ask for this build's post-publication run"),
    ("prepare-nightly-variant-primary", "Reuse a successful primary preparation"),
    ("prepare-nightly-variant-primary", "Download signing inputs (parallel)"),
    ("prepare-nightly-variant-primary", "Verify shipped libintl has its source"),
    ("prepare-nightly-variant", "Reuse a successful primary preparation"),
    ("prepare-nightly-variant", "Download signing inputs (parallel)"),
    ("prepare-nightly-variant", "Verify shipped libintl has its source"),
    ("find-nightly-next-recovery", "List newer pending nightly-next notarizations"),
    # RFD 0217: the signer's artifact downloads and lineage reads moved here, onto the finder's job token (its
    # release secrets stay the routing App and cmux-bot); recover-nightly-next-notarization makes no gh call.
    ("find-nightly-next-recovery", "Stage the pending notarizations for the signer"),
    # The tail's first job runs secret-free on the nightly's Linux label (no App keys there), so its two reads
    # go on github.token and wait through a refusal instead (tail run 45925996466 lost a build's notes on one).
    ("published-build", "Check the run that published"),
    ("published-build", "Download its record"),
    ("published-in", "Comment the build on its PRs"),
    # A git fetch of the published span (git's own limit, not the REST core budget gh spends).
    ("published-in", "Fetch the published span"),
    ("sign-release-notes", "Build and sign the release notes"),
    # A git fetch of the notes span with the job token (#58154), like published-in's "Fetch the published span":
    # git's own limit, not the REST core budget.
    ("sign-release-notes", "Fetch the commits since the newest published notes"),
    ("publish-nightly-reel", "Build and publish the reel"),
    ("build-nightly-app", "Look up the nightly app compiled on the same inputs"),
    ("build-nightly-app", "Stop when the run can no longer publish (before the compile)"),
    ("build-nightly-app", "Bundle the cmux-tui client"),
    ("build-nightly-app", "Stop when the run can no longer publish (before the upload)"),
}


def shared_token_only_steps(jobs: dict, names=PUBLISH_PATH) -> list[tuple[str, str]]:
    """The (job, step name) pairs among `names` that read GitHub on github.token with no App-token path."""
    found = []
    for name in names:
        installed = False
        for step in jobs[name].get("steps", []):
            if "gh_app_token.sh --install" in str(step.get("run", "")):
                installed = True
                continue
            tokens = [str(value) for source in (step.get("env") or {}, step.get("with") or {})
                      for key, value in source.items() if key in TOKEN_KEYS]
            if any(SHARED_TOKEN.search(t) and not APP_TOKEN_FIRST.search(t) for t in tokens) and not installed:
                found.append((name, str(step.get("name") or step.get("id"))))
    return found


# Publish-path steps that cap their own GitHub wait (GH_BUDGET_WAIT_MAX_SECONDS) instead of waiting out the hour.
# published-in's comments held tail run 46363374454 open 42 min asleep on github.token (Leo 2026-11-30: "why would
# that be a blocking step"); they post on the cmux-bot App's token and give up after 60 s of refusals.
BOUNDED_WAIT_STEPS = {
    ("published-in", "Comment the build on its PRs"): "scripts/ci/nightly-steps/published-in-comment-prs.sh",
    # Measurement only (continue-on-error): its two GitHub reads never wait out a budget past a minute.
    ("build-nightly-app", "Shadow: compare with the golden Release compile"):
        "scripts/ci/nightly-steps/shadow-compare-golden.sh",
}


class WorkflowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = _load_yaml_text(nightly_source())["jobs"]

    def test_publish_path_jobs_install_the_wrapper_before_their_gh_calls(self) -> None:
        for name in PUBLISH_PATH:
            steps = self.jobs[name]["steps"]
            installs = [i for i, s in enumerate(steps) if INSTALL.search(str(s.get("run", "")))]
            self.assertEqual(len(installs), 1, name)
            at = installs[0]
            # A signer job with no checkout admits the workflow commit's scripts by digest (RFD 0217).
            self.assertTrue(any("actions/checkout" in str(s.get("uses", "")) or s.get("id") == "signer-scripts"
                                for s in steps[:at]), name)
            # A token only git reads (FETCH_TOKEN: the warm builder's checkout) spends no REST budget.
            later_gh = [i for i, s in enumerate(steps)
                        if "github.token" in str({k: v for k, v in (s.get("env") or {}).items() if k != "FETCH_TOKEN"})
                        or "release-tag-token" in str(s.get("env", {}))]
            # Only prepare's reuse probe (before any checkout; a refusal prepares here), the nightly
            # product lookup (no gh: a bounded REST lookup whose every refusal is a miss) and the
            # unsigned-resume restore come first. The restore runs in every nightly-next sign run, so it
            # reads with the routing App's token (test_no_new_publish_path_step_reads_github_on_the_shared_token_alone).
            early = [i for i in later_gh if i < at]
            for i in early:
                resume = "nightly_next_unsigned_run != ''" in str(steps[i].get("if", ""))
                # gh_app_token.sh installs first so this wrapper wraps it (tests/test_gh_app_token.py).
                app_token = "gh_app_token.sh --install" in str(steps[i].get("run", ""))
                # ensure-gh.sh puts the gh this wrapper wraps on PATH, so it must come first; its one
                # pinned release download sends the job token (GH_PIN_TOKEN, #58418: Macs 403 anonymous).
                ensure_gh = steps[i].get("run") == "bash scripts/ci/nightly-steps/ensure-gh.sh"
                self.assertTrue(steps[i].get("id") in ("reuse", "nightly-product") or resume or app_token or ensure_gh,
                                (name, steps[i].get("name")))

    def test_no_new_publish_path_step_reads_github_on_the_shared_token_alone(self) -> None:
        new = [pair for pair in shared_token_only_steps(self.jobs) if pair not in SHARED_TOKEN_ONLY]
        self.assertEqual(new, [], "give each step an App-token path: mint one and pass "
                         "`steps.<mint>.outputs.token || github.token`, or install gh_app_token.sh earlier in its job")

    def test_the_failure_report_waits_through_a_rate_limit(self) -> None:
        # Run 45776501690: report-nightly-failure's github-script died on "API rate limit exceeded", so the
        # failed nightly opened no issue. Every github-script step of the job retries a rate-limited request.
        scripts = [s for s in self.jobs["report-nightly-failure"]["steps"] if "github-script" in str(s.get("uses", ""))]
        self.assertTrue(scripts)
        for step in scripts:
            script = step["with"]["script"]
            self.assertIn("require('./.publish-tooling/scripts/ci/nightly-steps/report-nightly-failure.cjs')", script)
            script = (ROOT / "scripts/ci/nightly-steps/report-nightly-failure.cjs").read_text()
            self.assertIn("github.hook.wrap('request'", script, step.get("name"))
            self.assertIn("x-ratelimit-reset", script, step.get("name"))
            self.assertIn("deadline", script, step.get("name"))

    def test_the_failure_close_waits_through_a_rate_limit(self) -> None:
        # Run 45823496118's close-nightly-failure-issue died on "API rate limit exceeded" (2026-11-26). It has no
        # checkout, so its github-script carries the same wrap inline. Since cmux#80787 the job calls
        # nightly-close-failure-issue.yml (a same-run workflow_call); its steps are that callee's job of the same name.
        job = self.jobs["close-nightly-failure-issue"]
        callee = job.get("uses", "")
        if callee.startswith("./.github/workflows/"):
            job = _load_yaml_text((ROOT / callee[2:]).read_text())["jobs"]["close-nightly-failure-issue"]
        scripts = [s for s in job["steps"] if "github-script" in str(s.get("uses", ""))]
        self.assertTrue(scripts)
        for step in scripts:
            script = step["with"]["script"]
            self.assertIn("github.hook.wrap('request'", script, step.get("name"))
            self.assertIn("x-ratelimit-reset", script, step.get("name"))
            self.assertIn("deadline", script, step.get("name"))

    def test_the_shared_token_detector(self) -> None:
        mint = {"name": "Mint", "id": "mint", "uses": "actions/create-github-app-token@x"}
        jobs = {"j": {"steps": [
            {"name": "alone", "env": {"GH_TOKEN": "${{ github.token }}"}},
            {"name": "secret", "with": {"github-token": "${{ secrets.GITHUB_TOKEN }}"}},
            mint,
            {"name": "app first", "env": {"GH_TOKEN": "${{ steps.mint.outputs.token || github.token }}"}},
            {"name": "app last", "env": {"GH_TOKEN": "${{ github.token || steps.mint.outputs.token }}"}},
            {"name": "other token", "env": {"GH_TOKEN": "${{ steps.mint.outputs.token }}"}},
            {"name": "not a token", "env": {"REPO": "${{ github.token }}"}},
            {"name": "install", "run": "bash scripts/ci/gh_app_token.sh --install"},
            {"name": "after the wrapper", "env": {"GH_TOKEN": "${{ github.token }}"}},
        ]}}
        self.assertEqual(shared_token_only_steps(jobs, ["j"]), [("j", "alone"), ("j", "secret"), ("j", "app last")])

    def test_every_dispatch_is_on_the_publish_path(self) -> None:
        for name, job in self.jobs.items():
            dispatches = [s for s in job.get("steps", []) if "gh workflow run" in str(s.get("run", ""))]
            if name in DISPATCH_NEVER_WAITS:
                for step in dispatches:
                    self.assertEqual(step.get("name"), DISPATCH_NEVER_WAITS[name], name)
                    self.assertEqual(str((step.get("env") or {}).get("GH_BUDGET_WAIT_MAX_SECONDS")), "0", name)
                    self.assertIs(step.get("continue-on-error"), True, name)
                continue
            if dispatches:
                self.assertIn(name, PUBLISH_PATH, name)

    def test_dispatches_move_to_app_pools(self) -> None:
        # Run 45562645699: with github.token's hour spent, the tick wake and the post-publication dispatch slept
        # 18.4 and 12.9 min for its reset after the feed was live. Each App installation has its own hour.
        for name, step_name in (("wake-nightly-next-tick", "Ask main's nightly-next tick"),
                                ("wake-nightly-next-tick", "Retry the commit that left the slot unless nightly-next moved"),
                                ("dispatch-published-in", "Ask for this build's post-publication run")):
            steps = self.jobs[name]["steps"]
            env = next(s for s in steps if s.get("name") == step_name).get("env") or {}
            self.assertIn("steps.cmux-bot-token.outputs.token", str(env.get("GH_TOKEN_SPARE")), (name, step_name))
            self.assertIn("env.CI_POOL_GH_TOKEN", str(env.get("GH_TOKEN_SPARES")), (name, step_name))
            self.assertTrue(any(s.get("id") == "cmux-bot-token" for s in steps), name)
            self.assertTrue(any("ci_pool_tokens.py" in str(s.get("run", "")) for s in steps), name)
            # App keys stay off the nightly mini.
            self.assertNotIn("CI_NIGHTLY_MINI", str(self.jobs[name]["runs-on"]), name)

    def test_publish_path_timeouts_leave_room_for_the_wait(self) -> None:
        for name in PUBLISH_PATH:
            timeout = mode_off_timeout(self.jobs[name].get("timeout-minutes", 360))
            by_track = NEXT_TIMEOUT.fullmatch(timeout)
            if by_track:
                # A shorter nightly-next bound only where that track makes no gh call.
                self.assertIn(name, NO_GH_ON_NIGHTLY_NEXT, name)
                timeout = by_track.group(2)
            self.assertGreaterEqual(int(timeout), 65, name)
            # A step bounded on its own that calls gh needs the hour too, or it times out mid-wait.
            for step in self.jobs[name]["steps"]:
                if "timeout-minutes" in step and "GH_TOKEN" in step.get("env", {}):
                    if name == "publish-nightly-reel" and step.get("id") == "clips":
                        # The fallback publisher can wait for quota when discovery returns no verdict.
                        self.assertEqual(step["env"].get("GH_BUDGET_WAIT_MAX_SECONDS"), "0")
                        self.assertEqual(step["timeout-minutes"], 1)
                        self.assertIs(step.get("continue-on-error"), True)
                        for step_name in ("Install ffmpeg", "Build and publish the reel"):
                            fallback = next(s for s in self.jobs[name]["steps"] if s.get("name") == step_name)
                            self.assertEqual(fallback["if"], "steps.clips.outputs.found != 'false'")
                        continue
                    script = BOUNDED_WAIT_STEPS.get((name, step.get("name")))
                    if script:
                        # Capped on purpose: its own wait bound sits inside the step's timeout, so it never sleeps to a reset.
                        cap = re.search(r'GH_BUDGET_WAIT_MAX_SECONDS="\$\{GH_BUDGET_WAIT_MAX_SECONDS:-(\d+)\}"',
                                        (ROOT / script).read_text())
                        self.assertIsNotNone(cap, script)
                        self.assertLess(int(cap.group(1)), int(mode_off_timeout(step["timeout-minutes"])) * 60, script)
                        continue
                    self.assertGreaterEqual(int(mode_off_timeout(step["timeout-minutes"])), 65, (name, step.get("name")))

    def test_the_attestation_signs_offline_and_never_waits_for_the_budget(self) -> None:
        job = self.jobs["attest-nightly-remote-daemon"]
        # The all-nightly reservation, then our nightly-only pool, never Blacksmith (nightlies run only on our runners; run 41717500642
        # attested on cmux67s-glaeda-nightly-only-3).
        cells = workflow_jobs.runs_on_cells(job)
        self.assertIsNotNone(cells, "attest-nightly-remote-daemon: runs-on has a matrix value nothing resolves")
        self.assertEqual(len(cells), 1, cells)
        runs_on = cells[0]
        self.assertNotIn("macos", runs_on)
        # cmux#85390 moved the nightly-only label to mac-nightly-only; either name is ours (RFD 0185).
        labels = ("mac-nightly-only", "glaeda-nightly-only-m4pro")
        self.assertTrue(any(f"vars.CI_NIGHTLY_ONLY_RUNNER == '{label}'" in runs_on for label in labels), runs_on)
        self.assertTrue(runs_on.endswith(tuple(f"|| vars.CI_NIGHTLY_ONLY_RUNNER || '{label}' }}}}" for label in labels)),
                        runs_on)
        self.assertNotIn("blacksmith", runs_on)
        self.assertNotIn("RUNNER_POOLS", runs_on)
        # decide for its pipeline output, and build-nightly-app, which retains the assets in a sign run;
        # nightly-next-one builds the same assets in one-job mode.
        self.assertEqual(job["needs"], ["decide", "build-nightly-app", "build-nightly-remote-daemon", "nightly-next-one"])
        self.assertGreaterEqual(int(mode_off_timeout(job["timeout-minutes"])), 65)
        # No consumer can put this advisory job back on the publication path,
        # directly or transitively. A budget wait must not delay the feed.
        for name, consumer in self.jobs.items():
            needs = consumer.get("needs", [])
            if isinstance(needs, str):
                needs = [needs]
            self.assertNotIn("attest-nightly-remote-daemon", needs, name)
        # The provenance is signed with no GitHub REST call and the API write gets one try: waiting for the
        # shared installation budget (--reserve 200) held this job 17.6 minutes in run 45562645699.
        steps = job["steps"]
        names = [s.get("name") for s in steps]
        for step in steps:
            self.assertNotIn("gh_budget_wait", str(step.get("run", "")), step.get("name"))
            self.assertNotIn("attest-build-provenance", str(step.get("uses", "")), step.get("name"))
        # nightly.yml runs the sign step as scripts/ci/nightly-steps/inline-11-*.sh to stay under GitHub's size
        # limit: read its commands in place.
        expanded = _load_yaml_text(nightly_text())["jobs"]["attest-nightly-remote-daemon"]["steps"]
        sign = expanded[[s.get("name") for s in expanded].index("Sign the SSH daemon provenance offline")]
        self.assertIn("scripts/ci/attest-offline/sign.mjs", sign["run"])
        self.assertIn("remote-daemon-assets/cmuxd-remote-*", sign["run"])
        self.assertNotIn("GH_TOKEN", sign.get("env", {}))
        keep = steps[names.index("Keep the SSH daemon provenance bundle")]
        self.assertIn("actions/upload-artifact@", keep["uses"])
        store = steps[names.index("Store the daemon attestation (one try, no budget wait)")]
        self.assertTrue(store.get("continue-on-error"))
        self.assertIn("attest-store.sh", store["run"])
        self.assertLess(names.index("Keep the SSH daemon provenance bundle"), names.index("Store the daemon attestation (one try, no budget wait)"))

    def test_the_app_engine_fetch_keeps_its_budget_wrapper(self) -> None:
        steps = self.jobs["build-nightly-app"]["steps"]
        names = [s.get("name") for s in steps]
        self.assertNotIn("Attest immutable SSH daemon assets", names)
        # The engine fetch's gh release fallback comes after the install too.
        self.assertLess(next(i for i, s in enumerate(steps) if INSTALL.search(str(s.get("run", "")))),
                        names.index("Fetch the Chromium engine"))
        self.assertGreaterEqual(int(mode_off_timeout(self.jobs["build-nightly-app"]["timeout-minutes"])), 90 + 60)

    def test_prepare_builds_when_its_reuse_probe_is_refused(self) -> None:
        for name in ("prepare-nightly-variant-primary", "prepare-nightly-variant"):
            probe = next(s for s in self.jobs[name]["steps"] if s.get("id") == "reuse")["run"]
            self.assertIn('if ! count="$(gh api', probe, name)
            self.assertIn("count=0", probe, name)


def _available_cpus():
    try:
        cpus = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        cpus = os.cpu_count() or 1
    try:
        raw = Path("/sys/fs/cgroup/cpu.max").read_text(encoding="utf-8").strip().split()
        if len(raw) == 2 and raw[0] != "max":
            quota, period = int(raw[0]), int(raw[1])
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
    except (OSError, ValueError):
        try:
            quota = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_quota_us").read_text(encoding="utf-8").strip())
            period = int(Path("/sys/fs/cgroup/cpu/cpu.cfs_period_us").read_text(encoding="utf-8").strip())
            if quota > 0 and period > 0:
                cpus = min(cpus, max(1, (quota + period - 1) // period))
        except (OSError, ValueError):
            pass
    return max(1, cpus)


def _run_one_parallel_test(item):
    cls_name, method_name = item
    cls = globals()[cls_name]
    suite = unittest.TestSuite([cls(method_name)])
    result = unittest.TestResult()
    suite.run(result)
    return (
        result.testsRun,
        [(str(t), err) for t, err in result.failures],
        [(str(t), err) for t, err in result.errors],
        len(result.skipped),
        len(result.expectedFailures),
        len(result.unexpectedSuccesses),
    )


def _run_parallel_main(priority_classes=(), serial_methods=(), priority_methods=()):
    t0 = time.monotonic()
    loader = unittest.defaultTestLoader
    all_work = []
    seen = set()
    for obj in list(globals().values()):
        if (
            isinstance(obj, type)
            and issubclass(obj, unittest.TestCase)
            and obj is not unittest.TestCase
            and obj.__module__ == __name__
            and globals().get(obj.__name__) is obj
            and obj not in seen
        ):
            seen.add(obj)
            for method in loader.getTestCaseNames(obj):
                all_work.append((obj.__name__, method))
    serial_set = set(serial_methods)
    unknown = serial_set - set(all_work)
    if unknown:
        raise ValueError(f"unknown serial_methods: {sorted(unknown)}")
    work = [item for item in all_work if item not in serial_set]
    serial_work = sorted(item for item in all_work if item in serial_set)
    prio_m = set(priority_methods)
    prio_c = set(priority_classes)
    work.sort(key=lambda item: (0 if item in prio_m else (1 if item[0] in prio_c else 2), item[0], item[1]))
    workers = min(len(work), min(_available_cpus(), 8))
    if workers < 2:
        unittest.main()
        return 0

    total_run = 0
    all_failures = []
    all_errors = []
    total_skipped = 0
    total_xfail = 0
    total_xpass = 0

    
    ctx = multiprocessing.get_context("fork")
    pool = ctx.Pool(processes=workers)
    try:
        for ran, fails, errs, sk, xf, xp in pool.imap_unordered(_run_one_parallel_test, work, chunksize=1):
            total_run += ran
            all_failures.extend(fails)
            all_errors.extend(errs)
            total_skipped += sk
            total_xfail += xf
            total_xpass += xp
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: fork workers run finite test methods
        raise
    else:
        pool.close()
        pool.join()  # bounded: fork workers run finite test methods

    for item in serial_work:
        ran, fails, errs, sk, xf, xp = _run_one_parallel_test(item)
        total_run += ran
        all_failures.extend(fails)
        all_errors.extend(errs)
        total_skipped += sk
        total_xfail += xf
        total_xpass += xp

    elapsed = time.monotonic() - t0
    out = sys.stderr
    for desc, err in sorted(all_errors, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"ERROR: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    for desc, err in sorted(all_failures, key=lambda kv: kv[0]):
        out.write("=" * 70 + "\n")
        out.write(f"FAIL: {desc}\n")
        out.write("-" * 70 + "\n")
        out.write(err)
        if not err.endswith("\n"):
            out.write("\n")
    out.write("-" * 70 + "\n")
    out.write(f"Ran {total_run} test{'' if total_run == 1 else 's'} in {elapsed:.3f}s\n\n")
    infos = []
    ok = not all_failures and not all_errors and not total_xpass
    out.write("OK" if ok else "FAILED")
    if all_failures:
        infos.append(f"failures={len(all_failures)}")
    if all_errors:
        infos.append(f"errors={len(all_errors)}")
    if total_skipped:
        infos.append(f"skipped={total_skipped}")
    if total_xfail:
        infos.append(f"expected failures={total_xfail}")
    if total_xpass:
        infos.append(f"unexpected successes={total_xpass}")
    if infos:
        out.write(f" ({', '.join(infos)})")
    out.write("\n")
    out.flush()
    return 0 if ok else 1


if __name__ == "__main__":
    if (
        unittest.main is unittest.TestProgram
        and set(sys.argv[1:]).issubset({"-v", "--verbose"})
        and os.environ.get("TEST_GH_BUDGET_WAIT_SERIAL") != "1"
        and _available_cpus() > 1
        and threading.active_count() == 1
        and not multiprocessing.current_process().daemon
        and "fork" in multiprocessing.get_all_start_methods()
    ):
        sys.exit(_run_parallel_main(('WrapperTests',)))
    unittest.main()
