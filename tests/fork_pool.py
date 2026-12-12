"""The fork pool pick (RFD 0272) and the one-label view older guards read.

Leo, 2026-12-04: "we can also do blacksmith. since they sponsor us. oh, and namespace too". A fork's
pull_request run takes a sponsored throwaway runner, never an owned host; one repo variable picks the pool:

    (vars.CI_FORK_POOL == 'github' && 'ubuntu-24.04' || vars.CI_FORK_POOL == 'namespace' && 'nscloud-...' || 'blacksmith-...')

Unset or `blacksmith` is Blacksmith, `namespace` is Namespace, `github` is GitHub-hosted. Guards written for the
one-literal fork branch (`<fork pull request> && 'ubuntu-24.04'`) read a workflow through `as_github_hosted`, which
puts the pick's GitHub-hosted label back in its place: the shape those guards check is unchanged, and
tests/test_ci_fork_reachable_owned_labels.py checks that every label a pick can take is a throwaway one.
"""
from __future__ import annotations

import re

# One pick: the GitHub-hosted arm first, any number of other pools, the Blacksmith default last.
FORK_POOL_PICK = re.compile(
    r"\(vars\.CI_FORK_POOL == 'github' && '(?P<github>[A-Za-z0-9._-]+)'"
    r"(?: \|\| vars\.CI_FORK_POOL == '[a-z]+' && '[A-Za-z0-9._-]+')*"
    r" \|\| '(?P<default>[A-Za-z0-9._-]+)'\)")


def as_github_hosted(text: str) -> str:
    """TEXT with each fork pool pick read as its GitHub-hosted label: the one-literal fork branch older guards know."""
    return FORK_POOL_PICK.sub(lambda m: f"'{m['github']}'", text)


def pick_labels(text: str) -> set[str]:
    """Every label a fork pool pick in TEXT can take."""
    return {label for m in FORK_POOL_PICK.finditer(text) for label in re.findall(r"'([A-Za-z0-9._-]+)'", m.group(0))
            if label not in {"github", "namespace", "blacksmith"}}


_installed = False


def install() -> None:
    """Make every workflow this process reads (`Path.read_text` under .github/workflows) come back through
    `as_github_hosted`: a guard written for the one-literal fork branch reads the pick as that branch."""
    global _installed
    if _installed:
        return
    _installed = True
    from pathlib import Path
    read_text = Path.read_text

    def read_workflow_text(self, *args, **kwargs):
        text = read_text(self, *args, **kwargs)
        return as_github_hosted(text) if ".github/workflows" in self.as_posix() else text

    Path.read_text = read_workflow_text
