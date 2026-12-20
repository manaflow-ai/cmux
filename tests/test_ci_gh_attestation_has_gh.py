#!/usr/bin/env python3
"""Every job that runs `gh attestation` on a Linux runner that may be self-hosted first takes a gh that has it.

The fleet's self-hosted Linux runners (vars.LINUX_RUNNER, RUNNER_POOLS linux_*) carry a gh older than
2.49, which has no `gh attestation`: cmux-tui-artifacts.yml's adopt-commit-manifest failed
`unknown command "attestation" for "gh"` in runs 44750222506, 44760559576 and 44782231694 on
2026-11-20, so no commit manifest was written and verify-cdn-publication went red.
`source scripts/ci/ensure-gh-attestation.sh` (#48350) keeps the PATH gh only when it has the command,
else puts the pinned, sha256-checked release first on PATH for this step and later ones. This checks that
every such job sources it in the gh step or an earlier one.

GitHub-hosted jobs (RUNNER_POOLS.provenance) and macOS jobs have a current gh and are exempt.
"""
from __future__ import annotations

import sys
import os
import re
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tests"))
import workflow_jobs  # noqa: E402
WORKFLOWS = sorted((ROOT / ".github" / "workflows").glob("*.y*ml"))
ENSURE = re.compile(r"ensure-gh-attestation\.sh\b")


def calls_gh_attestation(run: str) -> bool:
    return any(re.search(r"\bgh\s+attestation\b", line.split("#", 1)[0]) for line in run.splitlines())


def exempt(runs_on: str) -> bool:
    # A provenance job reads RUNNER_POOLS.provenance, or names GitHub-hosted Ubuntu itself since
    # scripts/ci/one_linux_label.py froze that read to the label it resolved to.
    return ("provenance" in runs_on or re.fullmatch(r"ubuntu-[a-z0-9.-]+", runs_on.strip()) is not None
            or re.search(r"macos", runs_on, re.I) is not None)


def violations(jobs: dict) -> list[str]:
    found = []
    for name, job in jobs.items():
        if not isinstance(job, dict) or exempt(workflow_jobs.runs_on(job)):
            continue
        ensured = False
        for step in job.get("steps") or []:
            for line in str(step.get("run") or "").splitlines():
                code = line.split("#", 1)[0]
                if ENSURE.search(code):
                    ensured = True
                elif calls_gh_attestation(code) and not ensured:
                    found.append(f"{name}: step {step.get('name') or step.get('id')!r} runs gh attestation "
                                 f"before sourcing scripts/ci/ensure-gh-attestation.sh")
                    break
    return found


_BASE_LOADER = getattr(yaml, "CBaseLoader", yaml.BaseLoader)


class GhAttestationHasGh(unittest.TestCase):
    def test_every_workflow(self) -> None:
        problems = []
        for path in WORKFLOWS:
            raw = path.read_text(encoding="utf-8")
            if "\\" not in raw and "attestation" not in raw:
                continue
            workflow = yaml.load(raw, Loader=_BASE_LOADER) or {}
            problems += [f"{path.name}: {v}" for v in violations(workflow.get("jobs") or {})]
        self.assertEqual(problems, [], "\n".join(problems))

    def test_detector_catches_a_fleet_job(self) -> None:
        verify = {"name": "verify", "run": "gh attestation verify x --repo r"}
        jobs = {
            "fleet": {"runs-on": "${{ vars.LINUX_RUNNER }}", "steps": [verify]},
            "hosted": {"runs-on": "${{ fromJSON(vars.RUNNER_POOLS).provenance }}", "steps": [verify]},
            "hosted-label": {"runs-on": "ubuntu-latest", "steps": [verify]},
            "ensured": {"runs-on": "${{ vars.LINUX_RUNNER }}",
                        "steps": [{"run": "source scripts/ci/ensure-gh-attestation.sh\n" + verify["run"]}]},
            "too-late": {"runs-on": "${{ vars.LINUX_RUNNER }}",
                         "steps": [verify, {"run": "source scripts/ci/ensure-gh-attestation.sh"}]},
        }
        self.assertEqual([v.split(":")[0] for v in violations(jobs)], ["fleet", "too-late"])


FAKE_GH = """#!/usr/bin/env bash
# A gh whose `attestation verify` is refused for rate limit the first $REFUSALS times.
if [[ "$1 $2 ${3:-}" == "attestation verify --help" ]]; then exit 0; fi
if [[ "$1 $2" == "api rate_limit" ]]; then echo "$RESET_AT"; exit 0; fi
n=$(cat "$COUNT" 2>/dev/null || echo 0); echo $((n + 1)) > "$COUNT"
if [[ "$1" == "attestation" && "$n" -lt "$REFUSALS" ]]; then
  echo partial; echo "HTTP 403: API rate limit exceeded for installation." >&2; exit 1
fi
if [[ "$1" == "broken" ]]; then echo "HTTP 404: Not Found" >&2; exit 1; fi
echo verified
"""


FAKE_DATE = """#!/usr/bin/env bash
cat "$TEST_CLOCK"
"""

FAKE_SLEEP = """#!/usr/bin/env bash
set -euo pipefail
now=$(cat "$TEST_CLOCK")
echo "$1" >> "$TEST_WAITS"
echo "$((now + $1))" > "$TEST_CLOCK"
"""


def run_wrapper(
    refusals: int, reset_in: int, budget: int, *args: str,
) -> tuple[subprocess.CompletedProcess, int, list[int]]:
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        for name, stub in {"gh": FAKE_GH, "date": FAKE_DATE, "sleep": FAKE_SLEEP}.items():
            fake = root / name
            fake.write_text(stub)
            fake.chmod(0o755)
        count = root / "count"
        waits = root / "waits"
        # Startup delays on a busy runner must never consume the fake reset window.
        clock = root / "clock"
        now = 1_700_000_000
        clock.write_text(f"{now}\n")
        env = {
            **os.environ,
            "PATH": f"{root}:{os.environ['PATH']}",
            "COUNT": str(count),
            "TEST_GH": str(root / "gh"),
            "REFUSALS": str(refusals),
            "RESET_AT": str(now + reset_in),
            "TEST_CLOCK": str(clock),
            "TEST_WAITS": str(waits),
            "CMUX_GH_RATE_LIMIT_WAIT_S": str(budget),  # short knob: the case's rate-limit wait budget against its RESET_AT; TEST_CLOCK and TEST_WAITS stand in for the clock and the sleep
            "RUNNER_TEMP": tmp,
        }
        env.pop("GITHUB_PATH", None)
        env.pop("JOB_END_EPOCH", None)
        env.pop("GH_HTTP_DEADLINE_AT", None)
        # Bind the stub even on runners that export a gh shell function.
        script = ('set -euo pipefail; gh() { "$TEST_GH" "$@"; }; '
                  f"source {ROOT}/scripts/ci/ensure-gh-attestation.sh; "
                  'gh_waiting_out_rate_limit "$@"')
        done = subprocess.run(["bash", "-c", script, "_", *args], env=env, capture_output=True, text=True,
                              timeout=60)
        calls = int(count.read_text()) if count.exists() else 0
        delays = [int(wait) for wait in waits.read_text().splitlines()] if waits.exists() else []
        return done, calls, delays


class WaitsOutRateLimit(unittest.TestCase):
    """Runs 45682713296 and 45683201692: the installer job's verify was refused for the shared token budget."""

    def test_a_refused_verify_runs_again_after_the_reset(self) -> None:
        done, calls, delays = run_wrapper(1, 1, 120, "attestation", "verify", "x")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(done.stdout, "verified\n", "only the successful attempt's stdout")
        self.assertEqual(calls, 2)
        self.assertEqual(delays, [6])
        self.assertIn("rate limit", done.stderr)

    def test_a_stale_reset_uses_the_fallback_delay(self) -> None:
        done, calls, delays = run_wrapper(1, 0, 120, "attestation", "verify", "x")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(calls, 2)
        self.assertEqual(delays, [60])

    def test_a_reset_past_the_budget_fails_without_waiting(self) -> None:
        done, calls, delays = run_wrapper(5, 3600, 60, "attestation", "verify", "x")
        self.assertNotEqual(done.returncode, 0)
        self.assertEqual(calls, 1)
        self.assertEqual(delays, [])
        self.assertIn("CMUX_GH_RATE_LIMIT_WAIT_S", done.stderr)

    def test_another_error_is_not_retried(self) -> None:
        done, calls, delays = run_wrapper(0, 0, 120, "broken")
        self.assertNotEqual(done.returncode, 0)
        self.assertEqual(calls, 1)
        self.assertEqual(delays, [])

if __name__ == "__main__":
    unittest.main()
