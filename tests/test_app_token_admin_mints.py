#!/usr/bin/env python3
"""A mint that asks for `permission-administration` names the routing App, never cmux-bot.

cmux-bot's installation (CMUX_BOT_APP_ID) is not granted the repository administration permission, and a mint
is all or nothing: a cmux-bot mint that asks for it fails with "The permissions requested are not granted to
this installation" on every run (cmux-next macOS placement, run 48395332285, 2026-12-09). Where the step's
fallback also minted cmux-bot (`vars.CMUX_BOT_APP_ID || vars.GLAEDA_ROUTE_APP_ID`), no token came back at all
and the repo-runner read (`/repos/.../actions/runners`, administration: read) never ran. The App scopes stay
as they are; the mint names the App that holds the permission.
"""
from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
STEP = re.compile(r"^(\s*)- (?:name|uses|id|run):")


def token_steps(text: str):
    """(first line number, step text) of each actions/create-github-app-token step."""
    lines = text.split("\n")
    for i, line in enumerate(lines):
        if "actions/create-github-app-token@" not in line:
            continue
        start = i
        while start > 0 and not STEP.match(lines[start]):
            start -= 1
        indent = len(STEP.match(lines[start]).group(1)) if STEP.match(lines[start]) else 0
        end = start + 1
        while end < len(lines):
            m = STEP.match(lines[end])
            if m and len(m.group(1)) <= indent:
                break
            if lines[end].strip() and len(lines[end]) - len(lines[end].lstrip()) < indent:
                break
            end += 1
        yield start + 1, "\n".join(lines[start:end])


def offenders(text: str, name: str) -> list[str]:
    found = []
    for line, step in token_steps(text):
        app = re.search(r"^\s*app-id:(.*)$", step, re.M)
        if app and "CMUX_BOT_APP_ID" in app.group(1) and re.search(r"^\s*permission-administration:", step, re.M):
            found.append(f"{name}:{line}")
    return found


class AdministrationMintsUseTheRoutingApp(unittest.TestCase):
    def test_no_cmux_bot_mint_asks_for_administration(self):
        found = []
        for path in sorted(WORKFLOWS.glob("*.yml")):
            found += offenders(path.read_text(), path.name)
        self.assertEqual(found, [], "these mints ask cmux-bot for administration, which its installation lacks: "
                                    "mint vars.GLAEDA_ROUTE_APP_ID / secrets.GLAEDA_ROUTE_APP_KEY instead")

    def test_the_reader_catches_a_cmux_bot_administration_mint(self):
        bad = """
      - name: Mint
        id: route-token
        uses: actions/create-github-app-token@abc
        with:
          app-id: ${{ vars.CMUX_BOT_APP_ID || vars.GLAEDA_ROUTE_APP_ID }}
          private-key: ${{ secrets.CMUX_BOT_APP_KEY }}
          permission-administration: read
      - name: Next
        run: true
"""
        self.assertEqual(offenders(bad, "x.yml"), ["x.yml:2"])
        good = bad.replace("vars.CMUX_BOT_APP_ID || ", "")
        self.assertEqual(offenders(good, "x.yml"), [])
        runners_only = bad.replace("permission-administration", "permission-organization-self-hosted-runners")
        self.assertEqual(offenders(runners_only, "x.yml"), [])


if __name__ == "__main__":
    unittest.main()
