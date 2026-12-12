#!/usr/bin/env python3
"""The fleet rule lints and the iPhone kit live-test sleeps check run before merge; the fleet lints on every change.

cmux's tests/test_ci_fleet_rule_lints.py (no kill-by-name commands; no fleet keychain item; no personal
workstation) ran only in the CI guard group and the post-merge car guards. A feat-cmux-next pull request without
full-ci runs neither before merge, so a new pattern kill merged unjudged and the lint went red on the base:
cmux#75183 (fixed by cmux#75864), then cmux#81598 and cmux#44183 (2026-12-12). Any tracked file can gain a match,
so scripts/ci/fast_gate_static_checks.py (the fast gates' "static checks (changed inputs)" job) runs it on every
change, and fails only on finding lines the base does not print. tests/test_ios_kit_live_test_sleeps.py had the
same gap (cmux#80987) and runs there on a change to the live tests.

Run: python3 -I cmux/tests/test_fast_gate_runs_post_merge_only_guards.py -v
"""
from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
# Imported by name, never loaded by path (tests/test_script_module_loads.py).
if str(ROOT / "scripts/ci") not in sys.path:
    sys.path.insert(0, str(ROOT / "scripts/ci"))
import fast_gate_static_checks as gate  # noqa: E402

# The lint flags its own pattern words, so a test that quotes its output builds them.
PK = "p" + "kill"
KA = "kill" + "all"
NAME = gate.FLEET_RULE_GUARD
HOW = ("signal only processes you started, by recorded PID or process group (kill PID, kill -- -PGID, " + PK + " -P PID of "
       "your own child); never " + PK + "/" + KA + " by name or pattern")


def guard_names(changed: list[str]) -> list[str]:
    return [g[0] for g in gate.selected(changed)]


def lint_output(*files: str) -> str:
    """What tests/test_ci_fleet_rule_lints.py prints when its process-kill test fails on FILES (cmux, 2026-12-12)."""
    lines = ["....F......", "=" * 70, f"FAIL: test_{PK} (__main__.FleetRuleLints)", "-" * 70,
             "Traceback (most recent call last):",
             f'  File "/tmp/static-checks-base-x/tests/test_ci_fleet_rule_lints.py", line 389, in test_{PK}',
             f"AssertionError: Lists differ: {PK} lint ({HOW}):"]
    lines += [f"  {f}: 1 new line(s) match; {HOW}" for f in files]
    lines += ["-" * 70, "Ran 11 tests in 18.112s", "", "FAILED (failures=1)"]
    return "\n".join(lines) + "\n"


class FleetRuleLintsRoute(unittest.TestCase):
    def test_the_culprits_paths_route_it(self):
        # The two files that turned the base red on 2026-12-12, each in a pull request that changed nothing else
        # the lint's old routes named.
        for path in ("scripts/cmux-next/bench-browser-daemon-first-call.sh", "scripts/e2e/tailnet-join-isolated.sh"):
            self.assertIn(NAME, guard_names([path]), path)

    def test_any_path_routes_it(self):
        for path in ("docs/x.md", "webviews/src/x.ts", "cmux-tui/crates/x/src/lib.rs", ".github/workflows/x.yml",
                     "Makefile", "tests/fleet-rule-allowlist.json"):
            self.assertIn(NAME, guard_names([path]), path)

    def test_it_runs_the_trees_own_lint(self):
        argv = next(g[1] for g in gate.GUARDS if g[0] == NAME)
        self.assertEqual(argv, ["python3", "-I", "tests/test_ci_fleet_rule_lints.py"])


class FleetRuleLintsJudge(unittest.TestCase):
    def test_a_file_the_base_already_fails_on_is_base_debt(self):
        out = lint_output("scripts/e2e/tailnet-join-isolated.sh")
        base = (1, out.replace("18.112s", "17.851s").replace("static-checks-base-x", "other"), 18.0)
        self.assertEqual(gate.judge({NAME: (1, out, 18.0)}, {NAME: base}), [])

    def test_a_new_file_with_a_match_is_the_pull_requests_red(self):
        base = (1, lint_output("scripts/e2e/tailnet-join-isolated.sh"), 18.0)
        merge = (1, lint_output("scripts/cmux-next/bench-browser-daemon-first-call.sh",
                                "scripts/e2e/tailnet-join-isolated.sh"), 18.0)
        self.assertEqual(gate.judge({NAME: merge}, {NAME: base}), [NAME])
        self.assertTrue(any("bench-browser-daemon-first-call.sh" in line
                            for line in gate.added_findings(merge[1], base[1])))

    def test_a_red_on_a_green_base_is_the_pull_requests(self):
        merge = (1, lint_output("scripts/e2e/tailnet-join-isolated.sh"), 18.0)
        self.assertEqual(gate.judge({NAME: merge}, {NAME: (0, "Ran 11 tests in 18s\n\nOK\n", 18.0)}), [NAME])


class LiveTestSleepsRoute(unittest.TestCase):
    # cmux#74957 and #79012 added unexplained sleeps under the iPhone kit's live tests; the test that refuses them
    # (cmux's tests/test_ios_kit_live_test_sleeps.py) ran only in the CI guard group and the car guards, and cmux#80987
    # fixed the base red it left.
    def test_a_live_test_change_routes_it(self):
        for path in ("cmux-next-ios/CmuxMobileKit/Tests/CmuxMobileLiveTests/LiveSessionTests.swift",
                     "tests/test_ios_kit_live_test_sleeps.py"):
            self.assertIn(gate.LIVE_SLEEPS_GUARD, guard_names([path]), path)
        argv = next(g[1] for g in gate.GUARDS if g[0] == gate.LIVE_SLEEPS_GUARD)
        self.assertEqual(argv, ["python3", "-I", "tests/test_ios_kit_live_test_sleeps.py"])


if __name__ == "__main__":
    unittest.main()
