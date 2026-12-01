#!/usr/bin/env python3
"""A cmux-next guard's pull-request filter covers every file its tests read (scripts/ci/guard_filter_coverage.py).

hosted#1651: cmux#60636 moved a call into scripts/ci/linux-release-sign.sh, which
tests/test_cmux_tui_feat_publish_order.py reads, and "release-notary guards at the tip" was SKIPPED on the PR."""
from __future__ import annotations

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import ci_steps  # noqa: E402
import guard_filter_coverage as coverage  # noqa: E402
import guard_step_inputs  # noqa: E402


def tree(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for name, text in files.items():
        (root / name).parent.mkdir(parents=True, exist_ok=True)
        (root / name).write_text(text)
    subprocess.run(["git", "-C", str(root), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


def step(name: str, inputs: list[str]) -> ci_steps.Step:
    return ci_steps.Step(name=name, job="linux", title=name, about=name, run="true", inputs=tuple(inputs))


# The hosted#1651 shape: the release-notary guard runs a test that reads a release script outside every filter.
INCIDENT = {
    "tests/test_cmux_tui_feat_publish_order.py":
        'SIGN = ROOT / "scripts" / "ci" / "linux-release-sign.sh"\nTEXT = SIGN.read_text()\n',
    "scripts/ci/linux-release-sign.sh": "scripts/cmux-machine-channel-point.sh\n",
    "scripts/cmux-machine-channel-point.sh": "echo point\n",
}
GUARD = ("Validate cmux-tui feat publish order", "python3 tests/test_cmux_tui_feat_publish_order.py", None, ())
# nightly-guards before #61515: the nightly workflows and tests, not the release scripts they read.
NIGHTLY_GUARDS = step("nightly-guards", [".github/workflows/nightly*.yml", "tests/test_nightly_*"])


def gaps(root: Path, filters: list[ci_steps.Step], guard: tuple = GUARD) -> list[str]:
    cov = coverage.Coverage(guard_step_inputs.Tree(root))
    return cov.gaps(guard_step_inputs.inputs_of(cov.tree, guard), filters)


class IncidentFixture(unittest.TestCase):
    def test_the_hosted_1651_release_script_is_a_gap(self) -> None:
        got = gaps(tree(INCIDENT), [NIGHTLY_GUARDS])
        self.assertIn("scripts/ci/linux-release-sign.sh", got)
        self.assertIn("tests/test_cmux_tui_feat_publish_order.py", got)

    def test_a_filter_naming_the_reads_closes_the_gap(self) -> None:
        fixed = step("nightly-guards", ["tests/test_cmux_tui_*", "scripts/ci/linux-release-sign.sh",
                                        "scripts/cmux-machine-channel-point.sh"])
        self.assertEqual(gaps(tree(INCIDENT), [fixed]), [])

    def test_any_one_filter_routing_a_read_covers_it(self) -> None:
        tests_only = step("guard-steps-reached", ["tests/*"])
        scripts_only = step("other", ["scripts/ci/*"])
        self.assertEqual(gaps(tree(INCIDENT), [tests_only, scripts_only]), [])
        self.assertEqual(gaps(tree(INCIDENT), [tests_only]), ["scripts/ci/linux-release-sign.sh"])

    def test_a_tree_glob_does_not_route_a_pull_request(self) -> None:
        # ci_steps.routed's pr_scope drops `**` inputs (named_input), so a `**` filter leaves its reads a gap.
        tests_only = step("guard-steps-reached", ["tests/*"])
        self.assertEqual(gaps(tree(INCIDENT), [tests_only, step("other", ["scripts/**"])]),
                         ["scripts/ci/linux-release-sign.sh"])

    def test_a_folder_read_is_one_gap_when_a_file_under_it_escapes(self) -> None:
        root = tree({"tests/test_walk.py": "from pathlib import Path\nROOT = Path(__file__).resolve().parents[1]\n"
                                           'for p in (ROOT / "docs" / "ci").glob("*.md"): p.read_text()\n',
                     "docs/ci/a.md": "a", "docs/ci/b.md": "b"})
        walk = ("Walk", "python3 tests/test_walk.py", None, ())
        covered = step("f", ["tests/*", "docs/ci/a.md"])
        got = gaps(root, [covered], walk)
        self.assertEqual(len(got), 1, got)
        self.assertTrue(got[0].startswith("docs/ci"), got)

    def test_a_new_gap_and_a_closed_one_both_fail_the_diff(self) -> None:
        new, closed = coverage.diff([("s", "a"), ("s", "b")], [("s", "b"), ("s", "c")])
        self.assertEqual(new, [("s", "a")])
        self.assertEqual(closed, [("s", "c")])

    def test_release_notary_steps_add_the_nightly_filter(self) -> None:
        table = ci_steps.load()
        names = [s.name for s in coverage.filters_for(table, frozenset({"release-notary"}))]
        self.assertIn("guard-steps-reached", names)
        self.assertIn("nightly-guards", names)
        self.assertNotIn("nightly-guards", [s.name for s in coverage.filters_for(table, frozenset({"ci"}))])


@unittest.skipUnless(os.environ.get("GUARD_FILTER_COVERAGE_FULL"), "the whole-tree pass takes minutes: GUARD_FILTER_COVERAGE_FULL=1")
class WholeTree(unittest.TestCase):
    def test_no_guard_reads_a_file_its_filters_miss_beyond_the_listed_gaps(self) -> None:
        new, closed = coverage.diff(coverage.all_gaps(), coverage.listed())
        self.assertEqual(new, [], "a guard reads a file no pull-request filter routes: add it to the filter's "
                                  "ci/steps.toml inputs, or list it: python3 scripts/ci/guard_filter_coverage.py --write")
        self.assertEqual(closed, [], "listed gaps are routed now: python3 scripts/ci/guard_filter_coverage.py --write")


if __name__ == "__main__":
    unittest.main()
