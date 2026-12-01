#!/usr/bin/env python3
"""Every file a cmux-next guard reads is one the route that runs it on a pull request takes
(scripts/ci/guard_filter_coverage.py).

hosted#1651: cmux#60636 moved a call into scripts/ci/linux-release-sign.sh, which
tests/test_cmux_tui_feat_publish_order.py reads, and "cmux-next guards / release-notary guards at the tip" was
SKIPPED on the PR: no route named that script."""
from __future__ import annotations

import os
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402
import guard_filter_coverage as coverage  # noqa: E402


def step(name: str, inputs: list[str], **kw) -> ci_steps.Step:
    return ci_steps.Step(name=name, job="linux", title=name, about=name, run="true", inputs=tuple(inputs), **kw)


# What the release-notary guard reads, as guard_read_paths.reads names it, at cmux#60636's head.
INCIDENT_READS = {
    "tests/test_cmux_tui_feat_publish_order.py",
    "scripts/ci/linux-release-sign.sh",
    "scripts/cmux-machine-channel-point.sh",
    ".github/workflows/nightly*.yml",
}
FILES = [
    "tests/test_cmux_tui_feat_publish_order.py",
    "scripts/ci/linux-release-sign.sh",
    "scripts/cmux-machine-channel-point.sh",
    ".github/workflows/nightly.yml",
    ".github/workflows/nightly-next.yml",
]
# The routes before #61515 and p1: nightly-guards named the nightly workflows and its tests, guard-steps-reached
# one level of scripts/ and tests/, and the cmux-next-guards.yml job's hand list had no release script.
NIGHTLY_GUARDS = step("nightly-guards", [".github/workflows/nightly*.yml", "tests/test_nightly_*"])
GUARD_STEPS_REACHED = step("guard-steps-reached", ["scripts/*", "tests/*"], land_gate=True)


def old_job(path: str) -> bool:
    return path.startswith(".github/")


def routes(*steps: ci_steps.Step, job=old_job) -> dict:
    out = {s.name: coverage.step_route(s) for s in steps}
    if job:
        out["release-notary job"] = job
    return out


class IncidentFixture(unittest.TestCase):
    def test_the_hosted_1651_release_script_is_a_gap(self) -> None:
        self.assertEqual(coverage.gaps(INCIDENT_READS, routes(NIGHTLY_GUARDS, GUARD_STEPS_REACHED), FILES),
                         ["scripts/ci/linux-release-sign.sh"])

    def test_a_route_naming_the_script_closes_the_gap(self) -> None:
        fixed = step("nightly-guards", [*NIGHTLY_GUARDS.inputs, "scripts/ci/linux-release-sign.sh"])
        self.assertEqual(coverage.gaps(INCIDENT_READS, routes(fixed, GUARD_STEPS_REACHED), FILES), [])

    def test_any_one_route_taking_a_read_covers_it(self) -> None:
        job = lambda path: path.startswith((".github/", "scripts/ci/"))  # noqa: E731
        self.assertEqual(coverage.gaps(INCIDENT_READS, routes(NIGHTLY_GUARDS, GUARD_STEPS_REACHED, job=job),
                                       FILES), [])

    def test_a_glob_read_is_a_gap_when_one_file_it_matches_escapes(self) -> None:
        only_nightly = step("nightly-guards", [".github/workflows/nightly.yml", "tests/*", "scripts/**"],
                            land_gate=True)
        self.assertEqual(coverage.gaps(INCIDENT_READS, routes(only_nightly, job=None), FILES),
                         [".github/workflows/nightly*.yml"])

    def test_a_tree_glob_does_not_route_a_pull_request(self) -> None:
        # --pr-scope drops a `**` input of a step that is neither nightly nor land_gate (ci_steps.named_input).
        wide = step("other", ["**"])
        self.assertIn("scripts/ci/linux-release-sign.sh",
                      coverage.gaps(INCIDENT_READS, routes(wide, NIGHTLY_GUARDS, job=None), FILES))

    def test_a_new_gap_and_a_closed_one_both_fail_the_ratchet(self) -> None:
        new, closed = coverage.diff([("s", "a"), ("s", "b")], [("s", "b"), ("s", "c")])
        self.assertEqual((new, closed), ([("s", "a")], [("s", "c")]))
        self.assertEqual(coverage.listed(ROOT / "no-such-dir"), [])

    def test_release_notary_takes_the_nightly_route_and_the_job(self) -> None:
        table = ci_steps.load()
        self.assertEqual(set(coverage.routes_for("release-notary", table)),
                         {"guard-steps-reached", "nightly-guards", "cmux-next-guards.yml release-notary"})
        self.assertEqual(set(coverage.routes_for("ci", table)), {"guard-steps-reached"})

    def test_a_compiled_route_agrees_with_ci_steps_routed(self) -> None:
        table = ci_steps.load()
        files = coverage.tracked()
        sample = files[:: max(1, len(files) // 300)] + ["ci/steps.toml", "ci/steps.d/nightly-guards.toml",
                                                         "scripts/ci/linux-release-sign.sh", "new/unknown.txt"]
        for name in ("guard-steps-reached", "nightly-guards", "tooling-tests-1"):
            fast = coverage.step_route(table.steps[name])
            for path in sample:
                self.assertEqual(fast(path), ci_steps.routed(table.steps[name], [path], pr_scope=True), (name, path))

    def test_the_real_routes_take_the_incident_script(self) -> None:
        table = ci_steps.load()
        got = coverage.gaps({"scripts/ci/linux-release-sign.sh", "tests/test_gh_budget_wait.py"},
                            coverage.routes_for("release-notary", table), coverage.tracked())
        self.assertEqual(got, [])


@unittest.skipIf(os.environ.get("GUARD_FILTER_COVERAGE_FAST"), "GUARD_FILTER_COVERAGE_FAST: fixtures only")
class WholeTree(unittest.TestCase):
    def test_no_guard_reads_a_file_its_routes_miss_beyond_the_listed_gaps(self) -> None:
        new, closed = coverage.diff(coverage.all_gaps(), coverage.listed())
        self.assertEqual(new, [], "a guard reads a file no pull-request route takes: route it "
                                  "(python3 scripts/ci/guard_read_paths.py --write, or the route's ci/steps.toml "
                                  "inputs), or list it: python3 scripts/ci/guard_filter_coverage.py --write")
        self.assertEqual(closed, [], "listed gaps are routed now: python3 scripts/ci/guard_filter_coverage.py --write")


if __name__ == "__main__":
    unittest.main()
