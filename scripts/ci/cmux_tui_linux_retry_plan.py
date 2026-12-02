#!/usr/bin/env python3
"""Which Linux legs of a cmux-tui artifacts run to build again in the same run.

cmux-tui-artifacts.yml's linux-retry-plan job runs it when build-linux failed. A Linux leg whose runner was
lost ("lost communication with the server": the job ends failure with no failed step), or that failed in a
step before its compile (checkout, toolchain, cache), has no verdict on the source. Run 46654549430 lost its
aarch64 musl runner 11 minutes in; the retry (cmux_tui_artifacts_retry.py) can only start once the whole run
has ended, which was 51 minutes later when the Mac leg finished, and the nightly waiting on that tree had
given up by then. build-linux-retry builds the lost legs at once, on the retry runner label, and publish
takes its result.

A leg that failed in a verdict step (the compile, a verify, a smoke test) is a real failure: nothing is
retried, as the run cannot publish. A leg that timed out is not retried either.

Reads the attempt's jobs as JSON objects, one per line, on stdin (`gh api --paginate .../jobs --jq '.jobs[]'`).
Prints `target_set=<linux|linux-x86_64|linux-aarch64|>` and one `note=` line per leg.
"""
from __future__ import annotations

import json
from pathlib import Path
import re
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))  # python3 -I and pin-cmux-tui.sh's file import
from github_job_log import job_output  # noqa: E402

TARGET_SETS = {
    "x86_64-unknown-linux-musl": "linux-x86_64",
    "aarch64-unknown-linux-musl": "linux-aarch64",
}
JOB_PREFIX = "build-linux / build "
# A failed step with one of these names is the leg's verdict on the source.
VERDICT_STEPS = ("Build ", "Verify ", "Smoke-test ", "Test the cargo groups", "Hand a cargo compile error")


# The classes of a finished build leg, by its failed step and, where a log is at hand, its text:
#   ok             it succeeded
#   lost-runner    failure or cancelled with no failed step, or a log that says the runner went away: retried
#   setup          it failed in a step before its compile (checkout, toolchain, cache): retried
#   compile-error  it failed in a verdict step and rustc named a coded error that is the source's (the same
#                  reading as cmux_tui_tree_handoff.job_compile_error): never retried, every leg of the same
#                  source fails the same way, and a waiter stops at once
#   build-failed   it failed in a verdict step with no compile error shown (a killed rustc, a link or network
#                  failure, or no log): not retried in the run; cmux_tui_artifacts_retry.py decides after it
#   timed-out      it ran out of time, or ended some other way
RETRIED = ("lost-runner", "setup")
RUNNER_LOST = re.compile(r"lost communication with the server|The runner has received a shutdown signal")
RUSTC_ERROR = re.compile(r"\berror\[E(\d{4})\][^\n]*")
RUNNER_CODES = frozenset({"0460", "0461", "0462", "0463", "0464", "0514", "0519", "0523", "0786"})
COULD_NOT_COMPILE = re.compile(r"\berror: could not compile `")
RUNNER_FAULT = re.compile(r"signal: 9\b|SIGKILL|SIGSEGV|out of memory|No space left on device|\bKilled\b")


def compile_error(output: str) -> str | None:
    """The first rustc error of the source's in the job output, or None."""
    if not COULD_NOT_COMPILE.search(output) or RUNNER_FAULT.search(output):
        return None
    for match in RUSTC_ERROR.finditer(output):
        if match.group(1) not in RUNNER_CODES:
            return match.group(0).strip()[:160]
    return None


def classify(job: dict, log_text: str | None = None) -> tuple[str, str]:
    """(class, why) for one finished build leg; LOG_TEXT is its log when the caller has read it."""
    conclusion = job.get("conclusion") or ""
    if conclusion == "success":
        return "ok", "succeeded"
    if conclusion not in ("failure", "cancelled"):
        return "timed-out", f"ended {conclusion or 'with no conclusion'}"
    failed = [step.get("name") or "" for step in job.get("steps") or [] if step.get("conclusion") == "failure"]
    runner = job.get("runner_name") or "its runner"
    if not failed:
        return "lost-runner", f"ended {conclusion} with no failed step on {runner} (a lost runner)"
    output = job_output(log_text) if log_text else ""
    if RUNNER_LOST.search(output):
        return "lost-runner", f"its log says {runner} went away in '{failed[0]}' (a lost runner)"
    verdicts = [name for name in failed if name.startswith(VERDICT_STEPS)]
    if not verdicts:
        return "setup", f"failed in the setup step '{failed[0]}', before its compile"
    error = compile_error(output)
    if error:
        return "compile-error", f"failed in '{verdicts[0]}' with {error}"
    return "build-failed", f"failed in '{verdicts[0]}'"


def leg_state(job: dict) -> tuple[str, str]:
    """("ok" | "retry" | "failed", why) for one finished Linux leg."""
    kind, why = classify(job)
    return ("ok" if kind == "ok" else "retry" if kind in RETRIED else "failed"), why


def plan(jobs: list[dict]) -> tuple[str, list[str]]:
    """(target_set, notes). target_set is "" when nothing is retried."""
    retry: list[str] = []
    notes: list[str] = []
    real_failure = False
    for target in TARGET_SETS:
        legs = [job for job in jobs if job.get("name") == JOB_PREFIX + target]
        if not legs:
            notes.append(f"{target}: no leg in this attempt")
            continue
        state, why = leg_state(legs[-1])
        notes.append(f"{target}: {why}")
        if state == "retry":
            retry.append(target)
        elif state == "failed":
            real_failure = True
    if real_failure or not retry:
        return "", notes
    if len(retry) == len(TARGET_SETS):
        return "linux", notes
    return TARGET_SETS[retry[0]], notes


def main() -> int:
    jobs = []
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            job = json.loads(line)
        except ValueError:
            continue
        if isinstance(job, dict):
            jobs.append(job)
    target_set, notes = plan(jobs)
    print(f"target_set={target_set}")
    for note in notes:
        print(f"note={note}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
