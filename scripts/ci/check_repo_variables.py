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
                            Blacksmith overflow is off (cloud_overflow_switch.py)
  CI_NEXT_DAEMON_POOL       the pool of feat-cmux-next's daemon tests, which gate
                            the nightly-next promotion (cmux-tui-artifacts.yml)
  CI_PIN_DAEMON_POOL        the pool of cmux-tui-pin-* pushes' daemon tests; empty,
                            they take CI_LIGHT_LANE_RUNNER (cmux-tui-artifacts.yml)

While that record exists, a runner variable holding exactly the failover the
switch wrote there is expected, not drift: an owned pool label in
MACOS_RUNNER_* is otherwise refused.
"""

from __future__ import annotations

import os
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from pr_runner_pool import PR_XCODE_VARIABLE, SLOTS_VARIABLE, slot_problems  # noqa: E402
from runner_label_policy import HOSTED_MACOS_LABEL, PolicyUnreadable, drifted_runner_variables  # noqa: E402
from cloud_overflow_switch import (RECORD_VARIABLE, TRUSTED_ACCEPTED_LABELS, TRUSTED_VARIABLE,  # noqa: E402
                                   parse_record)
from signing_runner_variables import allowed_value  # noqa: E402

RUNNER_VARIABLES_ENV = "CMUX_CI_RUNNER_VARIABLES"
ALL_VARIABLES_ENV = "CMUX_CI_ALL_VARIABLES"
# A glaeda-* runner label inside any repository variable value (not a runner or host name like test-host-1-glaeda-1).
# Leo, 2026-12-16: "BRO WHY DO WE STILL HAVE THE GLAEDA PREPEND LABELS GET RID OF THEM THE POINT OF GLAEDA IS NOT TO
# FUCK UP NAMING". RFD 0185 words only (mac-std, mac-gui, mac-trusted-std, ...).
GLAEDA_LABEL = re.compile(r"(?<![A-Za-z0-9_-])glaeda-[a-z0-9][a-z0-9._-]*")
# Variables that still hold glaeda labels: their writer (ci-dash fleet_gates, keyed by the live census labels) moves
# with the RFD 0185 phase 3 drop. Remove an entry when its writer is plain; never add one.
GLAEDA_VARIABLE_BASELINE = frozenset({"CI_FLEET_GATES"})
# A GitHub-hosted image label (ubuntu-24.04, ubuntu-latest, macos-15, windows-2025). No runner variable names one,
# a recorded overflow failover included. Leo, 2026-11-19, after a 2026-11-17 outage override kept cmux Linux jobs on
# GitHub-hosted Ubuntu all day: "Like, why the f*** do you keep having the f***ing GitHub hosted runners? F*** GitHub."
HOSTED_LABEL = re.compile(r"^(?:ubuntu|macos|windows)(?:-[\w.-]+)?$")
DAEMON_POOL_VARIABLE = "CI_NEXT_DAEMON_POOL"
SIDE_LANE_VARIABLE = "CI_SIDE_LANE_RUNNER"
PIN_POOL_VARIABLE = "CI_PIN_DAEMON_POOL"
LIGHT_LANE_VARIABLE = "CI_LIGHT_LANE_RUNNER"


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


def pin_pool_findings(pin_pool: str, daemon_pool: str, variables: dict[str, str]) -> tuple[list[str], list[str]]:
    """(problems, warnings) for the pool of cmux-tui-pin-* pushes' daemon tests.

    2026-10-21: every merged pull request pushes a cmux-tui-pin-* branch, and
    its daemon tests flooded the pull request side lane; on CI_NEXT_DAEMON_POOL
    they queue ahead of the tests that gate nightly-next. A set
    CI_PIN_DAEMON_POOL equal to either fails, and so does the light-lane
    fallback equal to the side lane. The fallback equal to CI_NEXT_DAEMON_POOL
    only warns: the light minis serve both until promotion gets its own label
    (claude-sr2). Empty values match nothing.
    """
    side = variables.get(SIDE_LANE_VARIABLE, "").strip()
    fix = f"Fix: set {PIN_POOL_VARIABLE} to a pool neither {DAEMON_POOL_VARIABLE} nor {SIDE_LANE_VARIABLE} uses"
    if pin_pool:
        for other, label, why in (
            (DAEMON_POOL_VARIABLE, daemon_pool, "ahead of the daemon tests that gate the nightly-next promotion"),
            (SIDE_LANE_VARIABLE, side, "in the pull request side lane"),
        ):
            if label and pin_pool == label:
                return [f"{PIN_POOL_VARIABLE}={pin_pool!r} is also {other}, so every cmux-tui-pin-* push queues "
                        f"its daemon tests {why}. {fix}"], []
        return [], []
    light = variables.get(LIGHT_LANE_VARIABLE, "").strip()
    via = f"{LIGHT_LANE_VARIABLE}={light!r} ({PIN_POOL_VARIABLE} is empty, so cmux-tui-pin-* daemon tests take it)"
    if light and light == side:
        return [f"{via} is also {SIDE_LANE_VARIABLE}, so every cmux-tui-pin-* push queues its daemon tests "
                f"in the pull request side lane. {fix}"], []
    if light and light == daemon_pool:
        return [], [f"{via} is also {DAEMON_POOL_VARIABLE}: pin pushes share {light!r} with the daemon tests "
                    f"that gate the nightly-next promotion. {fix}"]
    return [], []


def warnings(env: dict[str, str]) -> list[str]:
    """Shared pools that do not fail the run yet (pin_pool_findings)."""
    try:
        variables = {k: v for k, v in parse_runner_variables(env.get(RUNNER_VARIABLES_ENV, "")).items() if v.strip()}
    except ValueError:
        return []  # problems() reports it
    return pin_pool_findings(env.get(PIN_POOL_VARIABLE, "").strip(), env.get(DAEMON_POOL_VARIABLE, "").strip(),
                             variables)[1]


def glaeda_variable_problems(env: dict[str, str]) -> list[str]:
    """Every repository variable (ALL_VARIABLES_ENV, toJSON(vars)) whose value names a glaeda-* label."""
    import json
    raw = env.get(ALL_VARIABLES_ENV, "").strip()
    if not raw:
        return []
    try:
        variables = json.loads(raw)
    except ValueError:
        return [f"{ALL_VARIABLES_ENV} is not JSON: the workflow must pass toJSON(vars)"]
    found: list[str] = []
    for name, value in sorted((variables if isinstance(variables, dict) else {}).items()):
        labels = sorted(set(GLAEDA_LABEL.findall(str(value))))
        if labels and name not in GLAEDA_VARIABLE_BASELINE:
            found.append(f"{name} names glaeda-* label(s) {labels[:3]}: set it to the RFD 0185 word "
                         "(mac-std, mac-gui, mac-trusted-std, mac-nightly, ...) that live runners carry")
    for name in sorted(GLAEDA_VARIABLE_BASELINE):
        value = variables.get(name) if isinstance(variables, dict) else None
        if value is not None and not GLAEDA_LABEL.search(str(value)):
            found.append(f"{name} no longer names a glaeda-* label: drop it from GLAEDA_VARIABLE_BASELINE")
    return found


def problems(env: dict[str, str]) -> list[str]:
    found: list[str] = glaeda_variable_problems(env)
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
            daemon_pool = env.get(DAEMON_POOL_VARIABLE, "").strip()
            if daemon_pool and daemon_pool == variables.get(SIDE_LANE_VARIABLE, "").strip():
                # 2026-10-21: both named glaeda-side-std; the daemon tests queued 3 h behind
                # pull request side lanes and no nightly-next was promoted.
                found.append(f"{DAEMON_POOL_VARIABLE}={daemon_pool!r} is also {SIDE_LANE_VARIABLE}, so the daemon tests "
                             "that gate the nightly-next promotion queue behind pull request side lanes. "
                             "Fix: point it at a pool pull requests do not fill, or clear it for the promote pool")
            found.extend(pin_pool_findings(env.get(PIN_POOL_VARIABLE, "").strip(), daemon_pool, variables)[0])
            hosted = {name for name, value in variables.items() if HOSTED_LABEL.match(value.strip().lower())}
            for name in sorted(hosted):
                found.append(f"{name}={variables[name]!r}: a GitHub-hosted label, and no cmux job runs on GitHub-hosted "
                             f"runners. Fix: gh variable delete {name} -R manaflow-ai/cmux, or name a Blacksmith or "
                             "owned label")
            drifted = [entry for entry in drifted_runner_variables(variables) if entry[0] not in hosted]
            reported = {name for name, _, _ in drifted} | hosted
            for name, value in sorted(variables.items()):
                # Checked on their own: the drift policy accepts some labels (an older provider's,
                # say) that no signing job may run on.
                if name not in reported and not allowed_value(name, value):
                    found.append(f"{name}={value!r}: signing jobs run on it, so it may only name blacksmith-*, "
                                 "nscloud-ubuntu-*, or ubuntu-* (scripts/ci/signing_runner_variables.py)")
            for name, value, reason in drifted:
                if (switched.get(name) == value and not HOSTED_MACOS_LABEL.search(value.strip().lower())
                        and allowed_value(name, value)):
                    # The overflow switch's failover while Blacksmith is down; never a hosted Mac, and a
                    # variable signing jobs read is never excused for naming a reused machine, record or not.
                    continue
                found.append(f"{name}={value!r}: {reason}")
            trusted = variables.get(TRUSTED_VARIABLE, "").strip()
            if trusted and TRUSTED_VARIABLE not in hosted and trusted not in TRUSTED_ACCEPTED_LABELS:
                # Its readers accept only these, so any other value silently falls back to Blacksmith 4 vCPU.
                found.append(f"{TRUSTED_VARIABLE}={trusted!r}: its readers accept only "
                             + ", ".join(sorted(TRUSTED_ACCEPTED_LABELS)) + "; anything else falls back")
        except (ValueError, PolicyUnreadable) as error:
            found.append(str(error))
    for problem in slot_problems(env.get(SLOTS_VARIABLE), env.get(PR_XCODE_VARIABLE)):
        found.append(
            f"{problem}. The picker counts that as no owned machines. "
            "Fix: build-fleet/mini-ops/set-owned-slots.sh in cmuxterm-hq"
        )
    return found


def main() -> int:
    found = problems(dict(os.environ))
    warned = warnings(dict(os.environ))
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    lines = [f"- {p}" for p in found] or ["- every checked repository variable reads as intended"]
    lines += [f"- warning: {w}" for w in warned]
    if summary:
        with open(summary, "a", encoding="utf-8") as handle:
            handle.write("### Repository variables\n\n" + "\n".join(lines) + "\n")
    for warning in warned:
        print(f"::warning title=Repository variable::{warning}")
    for problem in found:
        print(f"::error title=Repository variable::{problem}")
    if not found:
        print("repository variables: ok")
    return 1 if found else 0


if __name__ == "__main__":
    sys.exit(main())
