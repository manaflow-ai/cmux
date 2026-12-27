#!/usr/bin/env python3
"""Regression & parity tests for perf(nightly-sim): Wave 1."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

import lint  # noqa: E402
import rc_dry  # noqa: E402
import routing_sim  # noqa: E402
import sim  # noqa: E402
import stepgraph  # noqa: E402
import workflow_gate  # noqa: E402


class NightlySimWave1Tests(unittest.TestCase):
    def test_stepgraph_baseline_zero_checkout_matches_disk_load(self) -> None:
        with tempfile.TemporaryDirectory(prefix="sg-wave1-") as tmp:
            repo = Path(tmp)
            wf_path = repo / stepgraph.WORKFLOW
            wf_path.parent.mkdir(parents=True)
            helper = repo / "scripts/ci/nightly-steps/demo-bg.sh"
            helper.parent.mkdir(parents=True)
            helper.write_text(
                "#!/usr/bin/env bash\n"
                "python3 scripts/ci/background_build.py start --state /tmp/st.d rust\n",
                encoding="utf-8",
            )
            wf_path.write_text(
                "name: Nightly\n"
                "on: workflow_dispatch\n"
                "jobs:\n"
                "  demo:\n"
                "    runs-on: macos-15\n"
                "    steps:\n"
                "      - name: Start bg\n"
                "        run: bash scripts/ci/nightly-steps/demo-bg.sh\n"
                "      - name: Publish\n"
                "        run: python3 scripts/publish-nightly-next-r2.py\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "init", "-q"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=repo, check=True)
            subprocess.run(["git", "config", "user.name", "Test"], cwd=repo, check=True)
            subprocess.run(["git", "add", "."], cwd=repo, check=True)
            subprocess.run(["git", "commit", "-q", "-m", "init"], cwd=repo, check=True)

            disk_findings = stepgraph.load(repo, wf_path, "demo", None)[1]
            # Modify the working tree so disk != HEAD and ensure baseline reads HEAD from git blobs
            wf_path.write_text("name: Modified\non: workflow_dispatch\njobs: {}\n", encoding="utf-8")
            base_findings = stepgraph.baseline(repo, "HEAD", "demo", None)
            self.assertEqual(base_findings, disk_findings)
            self.assertTrue(base_findings, "expected background window finding from committed helper script")

            with self.assertRaises(subprocess.CalledProcessError):
                stepgraph.baseline(repo, "nonexistent-rev-0000", "demo", None)

    def test_stepgraph_simulate_preserves_seeded_output(self) -> None:
        wf = {
            "jobs": {
                "demo": {
                    "steps": [
                        {"name": "A", "run": "python3 scripts/ci/background_build.py start --state /tmp/s bg1"},
                        {"name": "B", "run": "echo work"},
                        {"name": "Join", "run": "python3 scripts/ci/background_build.py join --state /tmp/s bg1"},
                        {"name": "Publish", "run": "python3 scripts/publish-nightly-next-r2.py"},
                    ]
                }
            }
        }
        steps = stepgraph.steps_of(wf, "demo", HERE)
        wins = stepgraph.windows(steps)
        table = {
            "A": {"samples": [5.0, 6.0, 7.0]},
            "B": {"p50": 10.0, "p90": 20.0},
            "Publish": {"p50": 3.0, "p90": 5.0},
            "background": {"bg1": {"p50": 25.0, "p90": 40.0}},
        }
        res1 = stepgraph.simulate(steps, wins, table, trials=200, seed=42)
        res2 = stepgraph.simulate(steps, wins, table, trials=200, seed=42)
        self.assertEqual(res1, res2)
        self.assertGreater(res1["wall_p50"], 20.0)
        self.assertEqual(res1["steps_without_history"], ["Join"])

    def test_rc_dry_fast_workflow_name_and_index_edge_cases(self) -> None:
        with tempfile.TemporaryDirectory(prefix="rc-wave1-") as tmp:
            root = Path(tmp)
            wf_dir = root / ".github/workflows"
            wf_dir.mkdir(parents=True)
            (wf_dir / "a-plain.yml").write_text("name: Plain Workflow\non: push\n", encoding="utf-8")
            (wf_dir / "b-single.yml").write_text("name: 'Single Quoted'\non: push\n", encoding="utf-8")
            (wf_dir / "c-double.yaml").write_text('name: "Double Quoted"\non: push\n', encoding="utf-8")
            (wf_dir / "d-comment.yml").write_text("name: With Comment # trailing\non: push\n", encoding="utf-8")
            (wf_dir / "e-colon.yml").write_text('name: "Has: Colon \\n Escaped"\non: push\n', encoding="utf-8")
            (wf_dir / "f-late.yml").write_text(("# comment\n" * 600) + "name: Far Down\non: push\n", encoding="utf-8")

            idx = rc_dry._workflow_name_index(root)
            self.assertEqual(idx["Plain Workflow"], wf_dir / "a-plain.yml")
            self.assertEqual(idx["Single Quoted"], wf_dir / "b-single.yml")
            self.assertEqual(idx["Double Quoted"], wf_dir / "c-double.yaml")
            self.assertEqual(idx["With Comment"], wf_dir / "d-comment.yml")
            self.assertEqual(idx["Has: Colon \n Escaped"], wf_dir / "e-colon.yml")
            self.assertEqual(idx["Far Down"], wf_dir / "f-late.yml")
            self.assertEqual(rc_dry.workflow_named(root, "Far Down"), wf_dir / "f-late.yml")
            self.assertIsNone(rc_dry.workflow_named(root, "Does Not Exist"))

    def test_workflow_gate_in_process_sim_and_no_temp_file_base_findings(self) -> None:
        with tempfile.TemporaryDirectory(prefix="wg-wave1-") as tmp:
            root = Path(tmp)
            wf_dir = root / ".github/workflows"
            wf_dir.mkdir(parents=True)
            wf_path = wf_dir / "demo.yml"
            wf_text = (
                "name: Demo\n"
                "on: pull_request\n"
                "jobs:\n"
                "  check:\n"
                "    runs-on: ubuntu-latest\n"
                "    steps:\n"
                "      - run: echo ok\n"
            )
            wf_path.write_text(wf_text, encoding="utf-8")
            doc = sim.load_yaml(wf_path)
            self.assertIsNone(workflow_gate.run_simulation(wf_path, root, ["pull_request"], wf=doc))

            # Verify base_findings parses proc.stdout without creating any temp file in wf_dir
            before_files = set(wf_dir.iterdir())
            with mock.patch.object(
                workflow_gate.subprocess,
                "run",
                return_value=mock.Mock(returncode=0, stdout=wf_text),
            ):
                base = workflow_gate.base_findings(wf_path, root, "HEAD")
            self.assertEqual(base, [])
            self.assertEqual(set(wf_dir.iterdir()), before_files)

    def test_routing_sim_literals_matches_all_condition_forms(self) -> None:
        expr = (
            "${{ github.repository_owner != 'manaflow-ai' && 'ubuntu-latest' || "
            "(vars.POOL == 'big' && 'cmux-linux-16c' || "
            "contains(github.ref, 'next') && 'cmux-linux-8c' || 'cmux-linux-4c') }}"
        )
        self.assertEqual(
            routing_sim._literals(expr),
            ("cmux-linux-16c", "cmux-linux-8c", "cmux-linux-4c"),
        )

    def test_sim_load_scenario_single_read_preserves_own_name(self) -> None:
        with tempfile.TemporaryDirectory(prefix="sim-wave1-") as tmp:
            d = Path(tmp)
            (d / "_baseline.json").write_text(json.dumps({"name": "base", "runs": []}), encoding="utf-8")
            child = d / "child.json"
            child.write_text(json.dumps({"extends": "_baseline.json", "extra": 1}), encoding="utf-8")
            loaded = sim.load_scenario(child)
            self.assertEqual(loaded["name"], "child")
            self.assertEqual(loaded["extra"], 1)

    def test_lint_sibling_findings_skips_target_and_finds_missing_script(self) -> None:
        with tempfile.TemporaryDirectory(prefix="lint-wave1-") as tmp:
            root = Path(tmp)
            wf_dir = root / ".github/workflows"
            wf_dir.mkdir(parents=True)
            skip = wf_dir / "nightly.yml"
            skip.write_text("name: N\non: push\njobs:\n  a:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python3 scripts/no-such-1.py\n")
            other = wf_dir / "nightly-other.yml"
            other.write_text("name: O\non: push\njobs:\n  b:\n    runs-on: ubuntu-latest\n    steps:\n      - run: python3 scripts/no-such-2.py\n")
            findings = lint.sibling_findings(root, skip)
            self.assertEqual(len(findings), 1)
            self.assertEqual(findings[0]["job"], "nightly-other.yml:b")


if __name__ == "__main__":
    unittest.main()
