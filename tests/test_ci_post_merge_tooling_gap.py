"""post_merge_batch.py tooling_gap: a probe of an old commit runs the tip's suite workflow on that commit's checkout.

Probe runs 46515635687 and 46515641270 (11-30 21:20Z) galloped cmux-tui-spec back to a79ee9465a22 and e4c1eb967ffb
(11-23); the tip's changes job called `affected_jobs.py gate`, which those commits lack, and both runs went red
("invalid choice: 'gate'", jobs 142190707780 and 142190753011) on feat-cmux-next.
"""

from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from argparse import Namespace
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import post_merge_batch as pmb  # noqa: E402

OLD = "a" * 40

WORKFLOW = """
jobs:
  changes:
    steps:
      - uses: ./.github/actions/mirror-checkout
      - uses: ./.github/workflows/inner.yml
      - run: |
          if [ ! -f scripts/ci/head_tier.py ]; then exit 0; fi
          tier=$(python3 -I scripts/ci/head_tier.py tier)
      - run: |
          python3 scripts/ci/affected_jobs.py gate --workflow x.yml \\
            --base "$base" --full-ci-follows-graph
      - working-directory: cmux-tui/sdk
        run: bash scripts/test.sh
"""
INNER = """
jobs:
  x:
    steps:
      - run: python3 .github/scripts/route.py --head HEAD
"""
AFFECTED_TIP = 'sub.add_parser("route")\nsub.add_parser("gate")\np.add_argument("--full-ci-follows-graph")\n'
AFFECTED_OLD = 'sub.add_parser("route")\n'


def fake(old: dict[str, str], tip: dict[str, str]):
    """at, tip and ids over two dicts of path -> text (the probed commit's and the tip's)."""
    def at(sha, path):
        return old.get(path)

    def tip_text(path):
        return tip.get(path)

    def ids(rev, path):
        if path == "":
            return "tree"
        files = tip if rev == "HEAD" else old
        return None if path not in files else str(hash(files[path]))
    return at, tip_text, ids


TIP = {
    ".github/workflows/suite.yml": WORKFLOW,
    ".github/workflows/inner.yml": INNER,
    ".github/actions/mirror-checkout/action.yml": "runs: {using: composite, steps: []}\n",
    "scripts/ci/affected_jobs.py": AFFECTED_TIP,
    "scripts/ci/head_tier.py": 'sub.add_parser("tier")\n',
    ".github/scripts/route.py": 'p.add_argument("--head")\n',
}


class ToolingGapTest(unittest.TestCase):
    def gap(self, old: dict[str, str]) -> str:
        return pmb.tooling_gap("suite.yml", OLD, *fake(old, TIP))

    def test_the_commit_the_tip_runs_whole_has_no_gap(self) -> None:
        self.assertEqual(self.gap(dict(TIP)), "")

    def test_a_subcommand_the_old_script_lacks_is_a_gap(self) -> None:
        got = self.gap({**TIP, "scripts/ci/affected_jobs.py": AFFECTED_OLD})
        self.assertIn("affected_jobs.py gate", got)

    def test_a_flag_the_old_script_lacks_is_a_gap(self) -> None:
        got = self.gap({**TIP, "scripts/ci/affected_jobs.py": 'sub.add_parser("route")\nsub.add_parser("gate")\n'})
        self.assertIn("--full-ci-follows-graph", got)

    def test_a_local_action_the_commit_lacks_is_a_gap(self) -> None:
        old = {k: v for k, v in TIP.items() if "mirror-checkout" not in k}
        self.assertIn("./.github/actions/mirror-checkout", self.gap(old))

    def test_a_used_reusable_workflow_is_read_at_the_tip_too(self) -> None:
        old = {k: v for k, v in TIP.items() if k != ".github/scripts/route.py"}
        self.assertIn("inner.yml` runs `.github/scripts/route.py`", self.gap(old))

    def test_a_script_the_step_looks_for_first_is_no_gap(self) -> None:
        old = {k: v for k, v in TIP.items() if k != "scripts/ci/head_tier.py"}
        self.assertEqual(self.gap(old), "")

    def test_a_working_directory_script_the_tip_root_lacks_is_no_gap(self) -> None:
        self.assertNotIn("test.sh", self.gap(dict(TIP)))

    def test_an_unreadable_commit_and_the_switch_say_nothing(self) -> None:
        at, tip, ids = fake({}, TIP)
        self.assertEqual(pmb.tooling_gap("suite.yml", OLD, at, tip, lambda rev, path: None), "")
        with unittest.mock.patch.dict("os.environ", {pmb.TOOLING_GAP_ENV: "0"}):
            self.assertEqual(pmb.tooling_gap("suite.yml", OLD, at, tip, ids), "")


class ToolingGapRealHistoryTest(unittest.TestCase):
    """The real cmux-tui-spec.yml at HEAD against a79ee9465a22, the commit the red probe ran, when this clone has it."""

    def test_the_red_probe_commit_has_a_gap_and_head_has_none(self) -> None:
        sha = "a79ee9465a2298089ae478ca81bfeb6b7b6bb982"
        if subprocess.run(["git", "cat-file", "-e", f"{sha}^{{commit}}"], cwd=ROOT, capture_output=True).returncode:
            self.skipTest("a79ee9465a22 is not in this clone")
        self.assertTrue(pmb.tooling_gap("cmux-tui-spec.yml", sha))
        head = subprocess.run(["git", "rev-parse", "HEAD"], cwd=ROOT, capture_output=True, text=True).stdout.strip()
        self.assertEqual(pmb.tooling_gap("cmux-tui-spec.yml", head), "")


class GallopToolingTest(unittest.TestCase):
    """gallop_target stops where the tip's tooling cannot run, probing the oldest commit before it that it can."""

    history = [f"{i:040x}" for i in range(1, 2000)]  # history[n]: n first parents back

    def back(self, sha: str, n: int) -> str:
        return self.history[n] if n < len(self.history) else ""

    def run_gallop(self, reds: set[int], boundary: int):
        sha_n = {s: i for i, s in enumerate(self.history)}
        probes = [{"status": "completed", "display_title": f"probe s j at {self.history[n]}", "id": n} for n in reds]

        def verdict_of(p, at):
            return "failure"

        def gap(suite, sha):
            return "lacks gate" if sha_n[sha] >= boundary else ""
        return pmb.gallop_target("s", "s / j", "j", self.history[0], probes, verdict_of, self.back, gap)

    def test_a_gallop_past_the_boundary_probes_the_oldest_runnable_commit(self) -> None:
        self.assertEqual(self.run_gallop({1, 2, 4, 8}, 12), (self.history[11], 11, "probe"))

    def test_red_at_the_oldest_runnable_commit_ends_the_gallop(self) -> None:
        self.assertEqual(self.run_gallop({1, 2, 4, 8, 11}, 12), (self.history[12], 12, "tooling"))

    def test_a_boundary_right_past_a_red_probe_ends_it_at_once(self) -> None:
        self.assertEqual(self.run_gallop({1, 2, 4, 8}, 9), (self.history[9], 9, "tooling"))

    def test_no_gap_gallops_as_before(self) -> None:
        self.assertEqual(self.run_gallop({1, 2, 4}, 10**6), (self.history[8], 8, "probe"))


class DispatchToolingGapTest(unittest.TestCase):
    def test_a_probe_the_tip_cannot_run_is_not_dispatched(self) -> None:
        probe = pmb.Probe("cmux-tui-spec", "cmux-tui-spec / clippy", "clippy", OLD, OLD, "", "1")
        api = unittest.mock.Mock()
        with unittest.mock.patch.object(pmb, "probe_tooling_gap", return_value="lacks gate"), unittest.mock.patch("sys.stderr"):
            self.assertFalse(pmb.dispatch_probe("o/r", "feat-cmux-next", probe, api=api))
        api.assert_not_called()
        with unittest.mock.patch.object(pmb, "probe_tooling_gap", return_value=""):
            self.assertTrue(pmb.dispatch_probe("o/r", "feat-cmux-next", probe, api=api))
        api.assert_called_once()


class PlanToolingGapTest(unittest.TestCase):
    def test_the_plan_of_a_probe_the_tip_cannot_run_runs_no_suite(self) -> None:
        out = Path(tempfile.mkdtemp()) / "out"
        args = Namespace(manifest=str(pmb.MANIFEST), mode=pmb.PROBE, suite="cmux-tui-spec", probe_sha=OLD, only="clippy", good=OLD,
                         pieces="", states="", github_output=str(out), summary="")
        try:
            with unittest.mock.patch.object(pmb, "tooling_gap", return_value="lacks gate"), \
                 unittest.mock.patch.object(pmb, "reusable_run", side_effect=AssertionError("no reuse lookup")):
                self.assertEqual(pmb.cmd_plan(args), 0)
            self.assertIn("suites= \n", out.read_text())
        finally:
            out.unlink(missing_ok=True)


if __name__ == "__main__":
    unittest.main()
