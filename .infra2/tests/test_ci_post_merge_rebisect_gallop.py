#!/usr/bin/env python3
"""A red MAX_REBISECTS bisects could not pin (scripts/ci/post_merge_batch.py stuck_reds) gallops back from its old
green and is bisected again over the wider range, instead of being named "a person should read them".
Ported from manaflow-ai/cmux#71638 (RFD 0284: scripts/ci lives here, CI runs ci-infra/stable over the checkout)."""

from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import post_merge_batch as pmb  # noqa: E402


def run(run_id: int, sha: str, created: str, *, status: str = "completed", title: str = "batch tick") -> dict:
    return {"id": run_id, "head_sha": sha, "created_at": created, "status": status, "display_title": title}


class RebisectGallopTest(unittest.TestCase):
    suites = {
        "web": pmb.Suite("web", "ci-web.yml", ["webviews/**"], {"check": "check"}),
        "rust": pmb.Suite("rust", "rust.yml", ["cmux-tui/**", "Cargo.lock"], {"test": "test"}),
    }

    def stuck_setup(self):
        verdicts = {"rust / test (linux, 1)": ("rust", "failure"), "rust / test (linux, 2)": ("rust", "failure")}
        runs = [run(3, "b" * 40, "2026-11-21T10:00:00Z"), run(2, "c" * 40, "2026-11-21T08:00:00Z"),
                run(1, "d" * 40, "2026-11-21T06:00:00Z")]
        red = {"rust / test (linux, 1)": ("rust", "failure"), "rust / test (linux, 2)": ("rust", "failure")}
        older = {3: (red, True), 2: (red, True), 1: ({k: ("rust", "success") for k in red}, True)}
        return verdicts, runs, older

    def rebisected(self):
        """stuck_setup's red after MAX_REBISECTS finished bisects of d..c with no revert."""
        verdicts, runs, older = self.stuck_setup()
        spent = [run(5 + i, "c" * 40, f"2026-11-21T09:{i:02d}:00Z", title=f"probe rust test at {'c' * 40}")
                 for i in range(pmb.MAX_REBISECTS)]
        for r in spent:
            older[r["id"]] = ({}, True)
        return verdicts, spent + runs, older

    def test_a_red_no_rebisect_could_pin_gallops_back_from_its_green_not_to_a_person(self) -> None:
        # Judge 46576709060 (12-01 04:34Z): five reds "2 bisects ... already ran with no revert; a person should read
        # them". Their confirm's green side was red at the bisect's own green (tooling-tests at f2bec31e92f).
        verdicts, runs, older = self.rebisected()
        start = lambda good, bad: "c" * 40 if good == "d" * 40 else "e" * 40
        back = lambda sha, n: f"{n:040x}" if sha == "d" * 40 and n == 1 else ""  # one commit of history before d
        name = "rust / test (linux, 1)"

        def judge(extra=(), **env):
            gallops: list = []
            skipped: dict = {}
            with mock.patch.dict(os.environ, env):
                got = pmb.stuck_reds("a" * 40, verdicts, list(extra) + runs, lambda rid: older[rid], self.suites, start,
                                     skipped=skipped, back=back, gallops=gallops)
            return got, gallops, skipped
        got, gallops, skipped = judge()
        self.assertEqual(got, [])
        self.assertEqual(gallops, [(name, "rust", f"{1:040x}", "d" * 40, 1)])
        self.assertIn("red at its green `ddddddddddd` too; galloping back 1 commits", skipped[name])
        self.assertNotIn("person", skipped[name])
        # Green one commit before the old green: bisected again over the wider range, a new chain.
        green = run(40, "9" * 40, "2026-11-21T09:30:00Z", title=f"probe rust test at {1:040x}")
        older[40] = ({name: ("rust", "success")}, True)
        got, gallops, _ = judge([green])
        self.assertEqual((got, gallops), ([(name, "rust", f"{1:040x}", "c" * 40)], []))
        # Red there too, and back runs out: named only, still no person.
        older[40] = ({name: ("rust", "failure")}, True)
        got, gallops, skipped = judge([green])
        self.assertEqual((got, gallops), ([], []))
        self.assertIn("no green galloping back", skipped[name])
        # vars.POST_MERGE_REBISECT_GALLOP=0: named only, as before, with no gallop.
        got, gallops, skipped = judge(POST_MERGE_REBISECT_GALLOP="0")
        self.assertEqual((got, gallops), ([], []))
        self.assertTrue(skipped[name].endswith("already ran with no revert; named only"), skipped[name])

    def test_a_rebisect_gallop_whose_wider_bisect_also_failed_gallops_further_once_per_judge_pass(self) -> None:
        verdicts, runs, older = self.rebisected()
        name = "rust / test (linux, 1)"
        one = f"{1:040x}"
        # Two finished bisects from the gallop green too (chain start e): it gallops back from that green next.
        start = lambda good, bad: {"d" * 40: "c" * 40, one: "e" * 40}.get(good, "f" * 40)
        back = lambda sha, n: {"d" * 40: one, one: f"{2:040x}"}.get(sha, "") if n == 1 else ""
        green = run(40, "9" * 40, "2026-11-21T09:30:00Z", title=f"probe rust test at {one}")
        older[40] = ({name: ("rust", "success")}, True)
        wide = [run(41 + i, "e" * 40, f"2026-11-21T09:4{i}:00Z", title=f"probe rust test at {'e' * 40}")
                for i in range(pmb.MAX_REBISECTS)]
        for r in wide:
            older[r["id"]] = ({}, True)
        gallops: list = []
        got = pmb.stuck_reds("a" * 40, verdicts, wide + [green] + runs, lambda rid: older[rid], self.suites, start,
                             skipped={}, back=back, gallops=gallops)
        self.assertEqual(got, [])
        self.assertEqual(gallops, [(name, "rust", f"{2:040x}", one, 1)])


if __name__ == "__main__":
    unittest.main()
