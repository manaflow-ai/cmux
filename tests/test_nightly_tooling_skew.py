#!/usr/bin/env python3
"""Every scripts/ci path and subcommand nightly.yml runs is in the tree it runs in, and runner-preflight says so first.

2026-12-12 14:45-21:29Z: eight NEXT nightlies (run 48987268239 first) built for ~50 min, then died in
nightly-next-one: `macos_matrix_gate.py: error: argument command: invalid choice: 'artifact-consumer-skipped'`.
nightly.yml at that commit called the subcommand; the checked-in macos_matrix_gate.py the run's .publish-tooling
holds did not have it until cmux#83209. Pull-request CI lays ci-stable's scripts/ci over the checkout, so this test
reads the checked-in tree through git (HEAD), the tree the nightly runs.
Leo, 2026-12-15: "maybe preempt some other fialure modes too ... accelerate our checks to fail fast and loud".
"""
from __future__ import annotations

import importlib.util
import subprocess
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
DETECTOR = ".github/scripts/nightly/tooling_skew.py"
WORKFLOW = ROOT / ".github/workflows/nightly.yml"


def detector():
    spec = importlib.util.spec_from_file_location("tooling_skew", ROOT / DETECTOR)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def head_tree(skew):
    """The checked-in tree when this is a git checkout (CI lays ci-stable's scripts/ci over the files), else the files."""
    probe = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--verify", "-q", "HEAD"], capture_output=True, text=True)
    if probe.returncode == 0:
        return skew.Tree(root=ROOT, rev=probe.stdout.strip())
    return skew.Tree(root=ROOT)


class NightlyToolingSkew(unittest.TestCase):
    def test_the_nightly_runs_only_scripts_and_subcommands_its_commit_has(self):
        skew = detector()
        tree = head_tree(skew)
        self.assertEqual(skew.gaps(tree.read(skew.WORKFLOW), tree), [])

    def test_the_detector_finds_a_missing_script_and_subcommand_and_passes_the_rest(self):
        skew = detector()
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            ci = root / "scripts/ci"
            (ci / "steps").mkdir(parents=True)
            (ci / "gate.py").write_text(
                "import argparse\np = argparse.ArgumentParser().add_subparsers(dest='command')\n"
                "for c in ('await-job', 'due'):\n    p.add_parser(c)\n")
            (ci / "plain.py").write_text("import sys\nprint(sys.argv)\n")
            (ci / "steps/one-job.sh").write_text('case "${1:-}" in\n  paths|inputs) :;;\n  final-dmg) :;;\nesac\n')
            workflow = "\n".join([
                "jobs:",
                "  a:",
                "    steps:",
                '      - run: python3 -I "$PUBLISH_TOOLING/ci/gate.py" await-job --job x',
                '      - run: python3 -I "$PUBLISH_TOOLING/ci/gate.py" artifact-consumer-skipped --job x',
                "      - run: python3 scripts/ci/plain.py rc-xl",
                '      - run: bash "$PUBLISH_TOOLING/ci/steps/one-job.sh" final-dmg && bash .publish-tooling/scripts/ci/steps/one-job.sh inputs',
                "      - run: bash .publish-tooling/scripts/ci/steps/one-job.sh wipe",
                "      - run: bash scripts/ci/steps/use-local.sh",
                "      - run: '[ -f scripts/ci/optional.sh ] && bash scripts/ci/optional.sh'",
                "        # bash scripts/ci/retired.sh (a comment)",
                "        sparse-checkout: |",
                "          /scripts/ci/retired.py",
                "      - run: curl https://raw.githubusercontent.com/o/r/refs/heads/ci-infra/stable/scripts/ci/elsewhere.sh",
            ])
            found = skew.gaps(workflow, skew.Tree(root=root))
        self.assertEqual(found, [
            ".github/workflows/nightly.yml:5 runs scripts/ci/gate.py artifact-consumer-skipped,"
            " a subcommand that scripts/ci/gate.py does not have",
            ".github/workflows/nightly.yml:8 runs scripts/ci/steps/one-job.sh wipe,"
            " a subcommand that scripts/ci/steps/one-job.sh does not have",
            ".github/workflows/nightly.yml:9 runs scripts/ci/steps/use-local.sh, which the tree it runs in does not have",
        ])

    def test_runner_preflight_runs_it_on_the_workflow_commit_before_anything_else_reads_scripts(self):
        steps = yaml.safe_load(WORKFLOW.read_text())["jobs"]["runner-preflight"]["steps"]
        names = [str(s.get("name", "")) for s in steps]
        src = next(i for i, s in enumerate(steps) if s.get("id") == "preflight-src")
        check = next(i for i, n in enumerate(names) if n.startswith("Nightly tooling-skew"))
        overlay = next(i for i, n in enumerate(names) if n.startswith("Use local cmux-infra scripts/ci"))
        self.assertLess(src, check)
        self.assertLess(check, overlay, "check the commit's own scripts before the host overlay changes them")
        self.assertIn(DETECTOR, steps[src]["run"], "runner-preflight has no checkout: the read step must fetch it")
        self.assertIn('mirror=$m', steps[src]["run"])
        self.assertIn(DETECTOR, steps[check]["run"])
        self.assertIn("$GITHUB_SHA", steps[check]["run"])
        self.assertLessEqual(int(steps[check].get("timeout-minutes", 99)), 1)


if __name__ == "__main__":
    unittest.main()
