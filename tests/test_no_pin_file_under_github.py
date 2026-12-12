#!/usr/bin/env python3
"""No pin file under .github comes back, and nothing outside the cmux-infra copy names one.

Leo, 2026-12-10: "these pins cant be like this. i already told you stop relying on pins". cmux#78691 stopped at
23:05Z on 2026-12-10 on a conflict in .github/ci-infra.pin alone (head 93118f8b, base 12b552dc): every land raced the
bump bot for that one line. RFD 0284 step 3 deleted it; cmux CI reads cmux-infra at the moving ci-stable ref
(vars.CI_INFRA_PIN, a repository variable and no file, freezes it for an incident). A *.pin file under .github is
the class this refuses, whatever its name; so is a reader that names one, so a revert cannot quietly come back
through a step table, a routing list or a gate.

scripts/ci/** is cmux-infra's copy (tests/test_scripts_ci_moved_to_cmux_infra.py); its readers go in cmux-infra.
"""
from __future__ import annotations

import os
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GUARD = "[deterministic guard]"
PIN_PATH = re.compile(r"\.github/[A-Za-z0-9_./-]*\.pin\b")
# The copy is edited in cmux-infra; this file names the class it refuses; the overlay test asserts a nightly step
# never copies the pin (assertNotIn), which is this guard's side, not a reader.
EXEMPT_PREFIXES = ("scripts/ci/",)
EXEMPT = {"tests/test_no_pin_file_under_github.py", "tests/test_nightly_overlay_source_outside_workspace.py"}


def tracked(*pathspec: str) -> list[str]:
    out = subprocess.run(["git", "-C", str(ROOT), "ls-files", "-z", "--", *pathspec],
                         capture_output=True, check=True).stdout
    return [p for p in os.fsdecode(out).split("\0") if p]


class NoPinFile(unittest.TestCase):
    def test_no_pin_file_under_github(self) -> None:
        pins = [p for p in tracked(".github") if p.endswith(".pin")]
        self.assertEqual(pins, [], f"{GUARD} a pin file under .github (RFD 0284: CI reads cmux-infra at ci-stable; "
                         "freeze it with vars.CI_INFRA_PIN, not a file): " + ", ".join(pins))

    def test_no_infra_manifest_under_github(self) -> None:
        # The copy's digest manifest went with the pin (RFD 0284 step 3, cmux#79953). Lanes hand-synced it to ci-stable
        # as late as cmux#81119 (2026-12-12 07:24Z); such a sync after the delete would quietly bring it back.
        manifests = [p for p in tracked(".github") if p.endswith(".manifest")]
        self.assertEqual(manifests, [], f"{GUARD} a cmux-infra copy manifest under .github (RFD 0284: CI reads "
                         "cmux-infra at ci-stable; nothing here keeps digests of it): " + ", ".join(manifests))

    def test_nothing_names_a_pin_file(self) -> None:
        excludes = [f":(exclude){p}" for p in (*EXEMPT_PREFIXES, *EXEMPT)]
        # --cached: what cmux commits. CI's ci-infra overlay lays cmux-infra's tests over the working tree only
        # (tests/test_ci_copy_guard_runs_on_every_pr.py among them); those are edited in cmux-infra, not here.
        out = subprocess.run(["git", "-C", str(ROOT), "grep", "--cached", "-n", "-I", "-E", PIN_PATH.pattern.replace(r"\b", ""),
                              "--", ".", *excludes], capture_output=True, text=True)
        self.assertIn(out.returncode, (0, 1), out.stderr)
        found = [":".join(line.split(":", 2)[:2]) for line in out.stdout.splitlines()
                 if PIN_PATH.search(line.split(":", 2)[-1])]
        self.assertEqual(found, [], f"{GUARD} names a .github/*.pin file (RFD 0284 deleted it): " + ", ".join(found))


if __name__ == "__main__":
    unittest.main()
