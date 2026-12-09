#!/usr/bin/env python3
"""Fail when a routing repository variable holds a value its reader ignores.

`gh variable set` changes CI routing without a pull request, so no PR check
ever sees the new value. The readers are forgiving on purpose: a malformed
CI_OWNED_POOL_SLOTS counts as zero minis and a forbidden runner label is
refused at dispatch, so a bad value shows up only as PRs quietly routed to
Blacksmith or lanes that never start. This runs the same validators the
readers use, on a schedule (.github/workflows/ci-repo-variables.yml), and turns
a bad value into a red run with an error annotation that names the fix.

Inputs, from the workflow's expression context (no token can read variables):
  CMUX_CI_RUNNER_VARIABLES  NAME=value per line, the runner-label variables
  CI_OWNED_POOL_SLOTS       the owned pool sizes pr_runner_pool.py reads
  CMUX_CI_XCODE_APP_PR      pairs a class entry in the slots with an Xcode
  CI_CLOUD_OVERFLOW_SAVED   the cloud overflow switch's record, present while
                            Blacksmith overflow is off (main's cloud_overflow_switch.py)
  RUNNER_POOLS              the pool labels runs-on reads; only a pool
                            .github/runners.json declares hosted may name a
                            GitHub-hosted runner

While that record exists, a runner variable holding exactly the failover the
switch wrote there is expected, not drift: an owned pool label in
MACOS_RUNNER_* is otherwise refused.
"""

from __future__ import annotations

import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from pr_runner_pool import PR_XCODE_VARIABLE, SLOTS_VARIABLE, slot_problems  # noqa: E402
from runner_label_policy import PolicyUnreadable, drifted_runner_variables  # noqa: E402
from signing_runner_variables import allowed_value  # noqa: E402

RUNNER_VARIABLES_ENV = "CMUX_CI_RUNNER_VARIABLES"
# The record main's overflow switch (ci-cloud-overflow-probe.yml, scripts/ci/cloud_overflow_switch.py on main)
# writes while Blacksmith overflow is off.
RECORD_VARIABLE = "CI_CLOUD_OVERFLOW_SAVED"


def parse_record(raw: str | None) -> dict | None:
    """The switch's record, or None when overflow is on. An unreadable record raises."""
    if not (raw or "").strip():
        return None
    record = json.loads(str(raw))
    if not isinstance(record, dict) or not isinstance(record.get("changed"), dict):
        raise ValueError(f"{RECORD_VARIABLE} is not a switch record")
    return record


# The JSON every `fromJSON(vars.RUNNER_POOLS).<pool>` reads, passed on its own (one line, not NAME=value).
POOLS_VARIABLE = "RUNNER_POOLS"
# Blacksmith's 12 vCPU macOS 26 label stalls for hours at a time (2026-10-20, -26, -28: no job started from
# about 02:11Z with 61 queued). These variables are a job's last resort after its picker, so one naming that
# label strands every job whose picker answered nothing. MACOS_RUNNER_26_LARGE names it on purpose and is read
# only where a picker already skips a stalled label. tests/test_ci_runs_on_fallback.py keeps literals off it.
LARGE_MAC = "blacksmith-12vcpu-macos-26"
LAST_RESORT_VARIABLES = ("MACOS_RUNNER_PR", "MACOS_RUNNER_26", "MACOS_RUNNER_IOS")


def parse_runner_variables(raw: str) -> dict[str, str]:
    variables: dict[str, str] = {}
    for line in raw.splitlines():
        if not line.strip():
            continue
        name, separator, value = line.strip().partition("=")
        if not separator or not name:
            raise ValueError(f"{RUNNER_VARIABLES_ENV} line {line.strip()!r} is not NAME=value")
        if name in variables:
            raise ValueError(f"{RUNNER_VARIABLES_ENV} repeats {name}: a variable's value spans lines")
        variables[name] = value
    return variables


def problems(env: dict[str, str]) -> list[str]:
    found: list[str] = []
    try:
        record = parse_record(env.get(RECORD_VARIABLE))
    except ValueError as error:
        record = None
        found.append(f"{RECORD_VARIABLE}: {error}; the switch cannot turn overflow back on. "
                     "Fix: restore the values it names by hand and delete it")
    switched = {name: change.get("after") for name, change in ((record or {}).get("changed") or {}).items()
                if isinstance(change, dict)}
    raw = env.get(RUNNER_VARIABLES_ENV, "")
    if not raw.strip():
        found.append(f"{RUNNER_VARIABLES_ENV} is empty: the workflow passed no runner variables to check")
    else:
        try:
            variables = {k: v for k, v in parse_runner_variables(raw).items() if v.strip()}
            for name, value, reason in drifted_runner_variables(variables):
                if switched.get(name) == value and allowed_value(name, value):
                    # The overflow switch's failover while Blacksmith is down. A variable signing
                    # jobs read is never excused for naming a reused machine, record or not.
                    continue
                found.append(f"{name}={value!r}: {reason}")
            for name in LAST_RESORT_VARIABLES:
                if variables.get(name, "").strip() == LARGE_MAC and switched.get(name) != LARGE_MAC:
                    found.append(f"{name}={LARGE_MAC!r}: a job's last resort on the 12 vCPU Blacksmith label, which "
                                 "stalls for hours. Fix: gh variable set " + name + " --body blacksmith-6vcpu-macos-26")
        except (ValueError, PolicyUnreadable) as error:
            found.append(str(error))
    pools = env.get(POOLS_VARIABLE, "")
    if not pools.strip():
        found.append(f"{POOLS_VARIABLE} is empty: the workflow passed no runner pools to check")
    else:
        for name, value, reason in drifted_runner_variables({POOLS_VARIABLE: pools}):
            found.append(f"{name}: {reason}. Fix: the pool writer, never a hand edit")
    for problem in slot_problems(env.get(SLOTS_VARIABLE), env.get(PR_XCODE_VARIABLE)):
        found.append(
            f"{problem}. The picker counts that as no owned machines. "
            "Fix: build-fleet/mini-ops/set-owned-slots.sh in cmuxterm-hq"
        )
    return found


def main() -> int:
    found = problems(dict(os.environ))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    lines = [f"- {p}" for p in found] or ["- every checked repository variable reads as intended"]
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write("### Repository variables\n\n" + "\n".join(lines) + "\n")
    for problem in found:
        print(f"::error title=Repository variable::{problem}")
    if not found:
        print("repository variables: ok")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
