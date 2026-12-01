#!/usr/bin/env python3
"""Whether a push onto a ready-to-land pull request may carry the previous head's test-compile verdict.

fleet-test-compile.yml compiles a pull request's test targets once, at the land handoff (the ready-to-land
label), and since 2026-11-29 (cmux#66643, CI_HEAVY_AT_LAND) not again on a later push of the labeled head. A
later push that is a base merge also carries `cmux/land-tier` (scripts/ci/head_tier.py), so nothing asked for
the compile again. That carried a verdict that was never a pass: cmux#57047's labeled head 897453d76 failed
fleet/test-compile at 14:12Z 2026-11-29 (run 46271500973, MacTeamAuthOwner.swift), a base merge at 15:03Z made
head f82afd8de, the run on it was skipped (46276245153), and it merged at 15:41Z. `cmux-next swift test` on
feat-cmux-next then failed its build at every tip run until cmux#68346 (18:17Z).

The rule: a push carries only a verdict that was not red and not still open. Of the previous head's check runs
named CHECKS (each name's newest) and its commit status STATUS:

- compile: any is red (failure, cancelled, timed_out, action_required, stale; status failure or error) or
  unfinished (a check run not completed, status pending), or the previous head cannot be read or is not named;
- carry: every one found passed or was skipped, or none ran there (the previous head carried too).

A red head therefore compiles on each push until one passes: a cancelled run counts as red, so a push that
cancels the previous push's compile does not carry its absence.

Prints `compile` or `carry` and a reason line on stderr. Exit 0 always: an error is `compile`.
"""

from __future__ import annotations

import argparse
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import head_tier  # noqa: E402

CHECKS = ("fleet test-compile plan", "fleet/test-compile")
STATUS = "cmux-next/test-compile"
PASSED = ("success", "neutral", "skipped")
ZERO = "0" * 40


def decide(checks: list | None, statuses: list | None) -> tuple[str, str]:
    """(`compile` or `carry`, why) from the previous head's check runs and combined statuses (module doc)."""
    if not isinstance(checks, list) or not isinstance(statuses, list):
        return "compile", "the previous head's checks or statuses could not be read"
    newest: dict[str, tuple[tuple[str, int], dict]] = {}
    for run in checks:
        if not isinstance(run, dict):
            return "compile", "a check run of the previous head is not an object"
        name = str(run.get("name") or "")
        if name not in CHECKS:
            continue
        key = (str(run.get("started_at") or ""), int(run.get("id") or 0))
        if name not in newest or key > newest[name][0]:
            newest[name] = (key, run)
    found = []
    for name in CHECKS:
        if name not in newest:
            continue
        run = newest[name][1]
        if run.get("status") != "completed":
            return "compile", f"the previous head's {name} had not finished ({run.get('status')})"
        if run.get("conclusion") not in PASSED:
            return "compile", f"the previous head's {name} ended {run.get('conclusion')}"
        found.append(f"{name} {run.get('conclusion')}")
    for item in statuses:
        if not isinstance(item, dict):
            return "compile", "a status of the previous head is not an object"
        if item.get("context") != STATUS:
            continue
        if item.get("state") != "success":
            return "compile", f"the previous head's {STATUS} status is {item.get('state')}"
        found.append(f"{STATUS} success")
        break
    return "carry", ", ".join(found) if found else "no test-compile ran on the previous head"


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", required=True)
    parser.add_argument("--before", default="", help="the previous head (github.event.before)")
    args = parser.parse_args(argv)
    before = args.before.strip()
    if len(before) != 40 or before == ZERO:
        word, why = "compile", "the event names no previous head"
    else:
        try:
            token = os.environ.get("GITHUB_TOKEN", "")
            word, why = decide(head_tier.checks_at(args.repo, before, token),
                               head_tier.statuses_at(args.repo, before, token))
        except Exception as error:  # an unread verdict is never carried
            word, why = "compile", f"reading the previous head failed ({type(error).__name__})"
    print(f"test-compile carry for {before[:9] or 'no previous head'}: {word} ({why})", file=sys.stderr)
    print(word)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
