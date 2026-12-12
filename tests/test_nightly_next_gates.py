#!/usr/bin/env python3
"""The NIGHTLY's gates are one list: .github/nightly-next-gates.toml.

2026-12-01: the feed stood still for 4.7 h, and three red jobs on feat-cmux-next were taken for the reason; one of
them (the cmux-tui daemon tests) has gated no nightly since 2026-10-28. What holds a commit off the feed is what
scripts/cmux-next/request-nightly-next.sh refuses it for, and nothing else, so the list is kept against that script:
every refusal it prints belongs to exactly one gate in the file, and every refusal the file names is in the script.
"""
from __future__ import annotations

import re
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GATES = ROOT / ".github" / "nightly-next-gates.toml"
SCRIPT = ROOT / "scripts" / "cmux-next" / "request-nightly-next.sh"
# A refusal of one commit: `echo "not promoting ${1:0:12}: <why>"`. The two closing tallies
# ("not promoting: the N newest commits ...") name no commit and are not gates.
REFUSAL = re.compile(r'echo "not promoting \$\{[a-z_0-9]+:0:12\}: ([^"]+)"')


def refusals(script: str) -> list[str]:
    return REFUSAL.findall(script)


def owners(gates: list[dict], refusal: str) -> list[str]:
    return [gate["id"] for gate in gates if any(refusal.startswith(prefix) for prefix in gate["refusals"])]


class GateListTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.doc = tomllib.loads(GATES.read_text(encoding="utf-8"))
        cls.gates = cls.doc["gate"]
        cls.script = SCRIPT.read_text(encoding="utf-8")

    def test_every_refusal_of_the_script_belongs_to_one_gate(self) -> None:
        printed = refusals(self.script)
        self.assertGreaterEqual(len(printed), 8, "the script's refusals were not found: has their wording moved?")
        for refusal in printed:
            self.assertEqual(len(owners(self.gates, refusal)), 1,
                             f'"not promoting <sha>: {refusal}" needs exactly one gate in {GATES.name}')

    def test_every_refusal_of_the_list_is_in_the_script(self) -> None:
        printed = refusals(self.script)
        for gate in self.gates:
            for prefix in gate["refusals"]:
                self.assertTrue(any(refusal.startswith(prefix) for refusal in printed),
                                f'gate {gate["id"]}: the script prints no refusal starting "{prefix}"')

    def test_a_gate_says_what_passes_and_its_switch_is_read_by_the_script(self) -> None:
        ids = [gate["id"] for gate in self.gates]
        self.assertEqual(len(ids), len(set(ids)))
        for gate in self.gates:
            self.assertTrue(gate["passes"].strip() and gate["refusals"], gate["id"])
            if "off" in gate:
                name, _, value = gate["off"].partition("=")
                self.assertRegex(self.script, rf'"\$\{{{name}:-[^}}]*\}}" != {value}', gate["id"])

    def test_what_is_not_a_gate_refuses_nothing(self) -> None:
        for row in self.doc["not_a_gate"]:
            self.assertTrue(row["check"].strip() and row["why"].strip())
        # The daemon tests: the script's tree step says they are not awaited, and no refusal names them.
        self.assertIn("The tree's daemon tests are not awaited", self.script)
        self.assertFalse([refusal for refusal in refusals(self.script) if "daemon test" in refusal])

    def test_a_refusal_no_gate_owns_is_caught(self) -> None:
        self.assertEqual(refusals('echo "not promoting ${1:0:12}: its moon is in the wrong phase"'),
                         ["its moon is in the wrong phase"])
        self.assertEqual(owners(self.gates, "its moon is in the wrong phase"), [])
        self.assertEqual(owners(self.gates, "precheck red: the build fleet's Release compile of it failed"),
                         ["release-compile"])
        self.assertEqual(refusals('echo "not promoting: no recent feat-cmux-next push with tree $key is promotable yet"'), [])


if __name__ == "__main__":
    unittest.main()
