"""Whose pull request is this: one of our agents, or a person.

Leo, 2026-11-29: "yo make sure we dont have nonsense in ci like there shouldnt be review or land gates esp for our
teammates. for ourselves, fine whatever. for everybody else, just keep stuff normal."

Agent gates (cmux/land-tier, cmux/ui-proof, the iOS land hold, risk evidence, private-names, language boundaries,
merge freeze, the Swift logic, size, crash and localization ratchets) apply to agent pull requests only. A person's
pull request (a teammate or an outside contributor) gets normal CI: build, tests, lint.

An agent pull request is one whose author is a bot or App account (user.type `Bot`, a login ending in `[bot]`), one
of our agent logins (AGENT_LOGINS), or whose head branch starts with an agent prefix (AGENT_HEAD_PREFIXES).
Workflows test the same thing with AGENT_PR_EXPR (tests/test_human_prs_normal_ci.py keeps the two in step).
"""
from __future__ import annotations

import json
import sys

# teamleaderleo opens PRs for the agents it runs ("for ourselves, fine whatever").
AGENT_LOGINS = ("teamleaderleo",)
AGENT_HEAD_PREFIXES = ("lane/",)

# The GitHub Actions expression form, for job `if:`s on pull_request and pull_request_target workflows.
AGENT_PR_EXPR = ("(github.event.pull_request.user.type == 'Bot' || endsWith(github.event.pull_request.user.login, '[bot]')"
                 " || github.event.pull_request.user.login == 'teamleaderleo'"
                 " || startsWith(github.event.pull_request.head.ref, 'lane/'))")


def is_agent(login: str, user_type: str = "", head_ref: str = "") -> bool:
    login = login or ""
    if login.startswith("app/"):  # gh's JSON names an App author app/NAME
        return True
    return (user_type == "Bot" or login.endswith("[bot]") or login in AGENT_LOGINS
            or any((head_ref or "").startswith(p) for p in AGENT_HEAD_PREFIXES))


def agent_pr(event: dict) -> bool:
    """Whether EVENT (a pull_request or pull_request_target payload) is an agent's pull request. No pull request in
    the event (a push, a dispatch): True, so every gate keeps its old behaviour there."""
    pr = event.get("pull_request")
    if not isinstance(pr, dict):
        return True
    user = pr.get("user") or {}
    if not user.get("login"):  # an unread author keeps every gate (fixtures, a payload without user)
        return True
    return is_agent(str(user.get("login") or ""), str(user.get("type") or ""), str((pr.get("head") or {}).get("ref") or ""))


if __name__ == "__main__":
    # pr_author.py LOGIN [TYPE] [HEAD_REF] -> prints agent|human
    a = sys.argv[1:] + ["", "", ""]
    print("agent" if is_agent(a[0], a[1], a[2]) else "human")
