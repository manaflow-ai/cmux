#!/usr/bin/env python3
"""Every oven-sh/setup-bun step runs with a private HOME.

setup-bun installs into $HOME/.bun/bin, and on the shared Linux runner pool every
elastic worker has the same HOME (/home/runner). A job whose pinned bun differs from
the one there copies its download over ~/.bun/bin/bun while another job runs it:
`ETXTBSY: text file is busy, copyfile ... -> /home/runner/.bun/bin/bun` (web-typecheck,
web-db-migrations, Web complexity candidate; CI run 46862102266). Main pins four
versions, so jobs flip-flop the shared binary. Giving the step
HOME=${{ runner.temp }}/setup-bun-home moves its install (and the PATH entry it adds)
under the job's own temp dir; the bun package cache (~/.bun/install/cache) is read by
later steps from the real HOME and is untouched.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# The complexity gate refuses a PR that edits its trusted policy file: that step takes HOME in a separate reviewed update.
TRUSTED_POLICY = {"web-complexity-trusted.yml"}
USES = re.compile(r"^(\s*)(- )?uses:\s*oven-sh/setup-bun@")
HOME_LINE = re.compile(r"^\s*HOME:\s*\$\{\{\s*runner\.temp\s*\}\}/[\w.-]+\s*$")


def step_block(lines: list[str], at: int) -> list[str]:
    m = USES.match(lines[at])
    key = len(m.group(1)) + (2 if m.group(2) else 0)
    start = at
    if not m.group(2):
        while start > 0 and not lines[start].lstrip().startswith("- "):
            start -= 1
    end = at + 1
    while end < len(lines) and (not lines[end].strip() or len(lines[end]) - len(lines[end].lstrip()) >= key):
        end += 1
    return lines[start:end]


def setup_bun_steps():
    for path in sorted((ROOT / ".github").rglob("*.y*ml")):
        if path.name in TRUSTED_POLICY:
            continue
        lines = path.read_text().split("\n")
        for i, line in enumerate(lines):
            if USES.match(line):
                yield path.relative_to(ROOT), i + 1, step_block(lines, i)


class SetupBunPrivateHome(unittest.TestCase):
    def test_every_step_sets_a_private_home(self):
        steps = list(setup_bun_steps())
        self.assertGreater(len(steps), 0)
        bad = []
        for path, line, block in steps:
            in_env = False
            ok = False
            for text in block:
                if re.match(r"^\s*(- )?env:\s*$", text):
                    in_env = True
                elif in_env and HOME_LINE.match(text):
                    ok = True
            if not ok:
                bad.append(f"{path}:{line}")
        self.assertEqual(
            bad,
            [],
            "oven-sh/setup-bun without env HOME: ${{ runner.temp }}/... writes the shared ~/.bun/bin "
            "(ETXTBSY on the shared runner HOME): " + ", ".join(bad),
        )


if __name__ == "__main__":
    unittest.main()
