#!/usr/bin/env python3
"""Set manaflow-ai/cmux's CI routing variables from the checked-in .github/repo-variables.json.

`gh variable set` by hand changes routing with no pull request (check_repo_variables.py's docstring).
This makes the change a reviewed file instead: .github/workflows/ci-repo-variables-apply.yml runs
this on main only, after a merge that edits the file (or a dispatch on main).

  apply_repo_variables.py [--file F] [--dry-run]

Inputs: CMUX_CI_RUNNER_VARIABLES, CI_OWNED_POOL_SLOTS, CMUX_CI_XCODE_APP_PR from the workflow's
`vars` context (the live values), as check_repo_variables.py reads them. Steps:
1. Every name in the file must be in ALLOWED (routing labels and pool sizes; never a secret).
2. The live values with the file's laid over them must pass check_repo_variables.problems().
3. Each name whose desired value differs from the live one is set with `gh variable set`
   (GH_TOKEN: a token with this repository's variables write permission, nothing more),
   then read back with `gh variable get`; a mismatch fails the run.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import check_repo_variables as check  # noqa: E402

REPO = "manaflow-ai/cmux"
DEFAULT_FILE = Path(__file__).resolve().parents[2] / ".github" / "repo-variables.json"
SLOTS = "CI_OWNED_POOL_SLOTS"
PIN = "CMUX_CI_XCODE_APP_PR"
# Runner-label variables: the 26.6 -> 27.2 set (ci-repo-variables run 46248053315) and the gateway
# labels the step dispatcher reads. A new name joins here in a reviewed PR.
RUNNER_NAMES = frozenset({
    "CI_COMPILE_CHECK_GATEWAY", "CI_EVAL_STEP_GATEWAY", "CI_TEST_COMPILE_GATEWAY", "CI_TIP_TEST_COMPILE_GATEWAY",
    "CI_LIGHT_LANE_RUNNER", "CI_NIGHTLY_NEXT_BUILD_RUNNER", "CI_NIGHTLY_NEXT_TRUSTED_POOL", "CI_SEED_TRUSTED_POOL",
    "CI_SIDE_LANE_RUNNER", "MACOS_RUNNER_15", "MACOS_RUNNER_26", "MACOS_RUNNER_26_LARGE", "MACOS_RUNNER_DISPLAY",
    "MACOS_RUNNER_DUAL_XCODE", "MACOS_RUNNER_IOS", "MACOS_RUNNER_PR",
})
ALLOWED = RUNNER_NAMES | {SLOTS, PIN}
LABEL = re.compile(r"[a-z0-9][a-z0-9.-]{0,99}")
PIN_VALUE = re.compile(r"/Applications/Xcode_[0-9]+(\.[0-9]+)*\.app")


def load(path: Path) -> dict[str, str]:
    """NAME -> the exact string `gh variable set` writes."""
    data = json.loads(path.read_text())
    variables = data.get("variables")
    if not isinstance(variables, dict) or not variables:
        raise ValueError(f"{path}: want a non-empty \"variables\" object")
    out: dict[str, str] = {}
    for name, value in variables.items():
        if name not in ALLOWED:
            raise ValueError(f"{name}: not an allowed routing variable (apply_repo_variables.ALLOWED)")
        if name == SLOTS:
            if not isinstance(value, dict):
                raise ValueError(f"{SLOTS}: want an object of label -> count")
            out[name] = json.dumps(value, separators=(", ", ": "))
        elif name == PIN:
            if not isinstance(value, str) or not PIN_VALUE.fullmatch(value):
                raise ValueError(f"{PIN}={value!r}: want /Applications/Xcode_<version>.app")
            out[name] = value
        else:
            if not isinstance(value, str) or not LABEL.fullmatch(value):
                raise ValueError(f"{name}={value!r}: want one runner label")
            out[name] = value
    return out


def live(env: dict[str, str]) -> dict[str, str]:
    values = {k: v for k, v in check.parse_runner_variables(env.get(check.RUNNER_VARIABLES_ENV, "")).items()}
    for name in (SLOTS, PIN):
        values[name] = env.get(name, "")
    return values


def merged_env(env: dict[str, str], desired: dict[str, str]) -> dict[str, str]:
    """The check's inputs as they will be after the apply."""
    runner = check.parse_runner_variables(env.get(check.RUNNER_VARIABLES_ENV, ""))
    runner.update({k: v for k, v in desired.items() if k in RUNNER_NAMES})
    out = dict(env)
    out[check.RUNNER_VARIABLES_ENV] = "\n".join(f"{k}={v}" for k, v in runner.items())
    for name in (SLOTS, PIN):
        if name in desired:
            out[name] = desired[name]
    return out


def changes(env: dict[str, str], desired: dict[str, str]) -> dict[str, str]:
    current = live(env)
    return {k: v for k, v in desired.items() if current.get(k, "").strip() != v}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--file", type=Path, default=DEFAULT_FILE)
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)
    env = dict(os.environ)
    try:
        desired = load(args.file)
        found = check.problems(merged_env(env, desired))
    except ValueError as error:
        print(f"::error::{error}")
        return 1
    if found:
        for problem in found:
            print(f"::error::{problem}")
        return 1
    todo = changes(env, desired)
    if not todo:
        print("every variable already matches the file")
        return 0
    failed = 0
    for name, value in sorted(todo.items()):
        print(f"{'would set' if args.dry_run else 'set'} {name}={value}")
        if args.dry_run:
            continue
        subprocess.run(["gh", "variable", "set", name, "--repo", REPO, "--body", value], check=True)
        got = subprocess.run(["gh", "variable", "get", name, "--repo", REPO],
                             check=True, capture_output=True, text=True).stdout.strip()
        if got != value:
            print(f"::error::{name}: read back {got!r}, wanted {value!r}")
            failed = 1
    return failed


if __name__ == "__main__":
    sys.exit(main())
