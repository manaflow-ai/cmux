#!/usr/bin/env python3
"""Tests for Critical-Path Method (CPM) DAG scheduling in scripts/cmux-next/run-check-pieces.py."""
from __future__ import annotations

import importlib.util
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/run-check-pieces.py"


def _load_module():
    spec = importlib.util.spec_from_file_location("run_check_pieces_cpm", SCRIPT)
    assert spec and spec.loader
    mod = importlib.util.module_from_spec(spec)
    sys.modules[spec.name] = mod
    spec.loader.exec_module(mod)
    return mod


RCP = _load_module()


class CheckPiecesCPMTests(unittest.TestCase):
    def test_cpm_forward_backward_pass_and_slack_on_diamond_dag(self):
        """Exact ES, EF, LS, LF, slack, bottom-level, and critical-path verification on a DAG."""
        # A(2) -> B(5) -> D(3)  [total 10, critical]
        # A(2) -> C(1) -> D(3)  [total 6, slack 4]
        pieces = ["A", "B", "C", "D"]
        barriers = [True, False, False, True]
        edges = [(0, 1), (0, 2), (1, 3), (2, 3)]
        durations = [2.0, 5.0, 1.0, 3.0]

        nodes, makespan, crit = RCP.compute_cpm(pieces, barriers, edges, durations)
        self.assertEqual(makespan, 10.0)
        self.assertEqual(crit, [0, 1, 3])
        self.assertEqual((nodes[0].es, nodes[0].ef, nodes[0].ls, nodes[0].lf, nodes[0].slack, nodes[0].bottom_level),
                         (0.0, 2.0, 0.0, 2.0, 0.0, 10.0))
        self.assertEqual((nodes[1].es, nodes[1].ef, nodes[1].ls, nodes[1].lf, nodes[1].slack, nodes[1].bottom_level),
                         (2.0, 7.0, 2.0, 7.0, 0.0, 8.0))
        self.assertEqual((nodes[2].es, nodes[2].ef, nodes[2].ls, nodes[2].lf, nodes[2].slack, nodes[2].bottom_level),
                         (2.0, 3.0, 6.0, 7.0, 4.0, 4.0))
        self.assertEqual((nodes[3].es, nodes[3].ef, nodes[3].ls, nodes[3].lf, nodes[3].slack, nodes[3].bottom_level),
                         (7.0, 10.0, 7.0, 10.0, 0.0, 3.0))

    def test_cycle_detection_raises(self):
        """Kahn's topological sort rejects cyclic graphs loudly."""
        with self.assertRaises(ValueError):
            RCP.compute_cpm(["A", "B"], [False, False], [(0, 1), (1, 0)], [1.0, 1.0])
        with self.assertRaises(ValueError):
            RCP.compute_cpm(["A"], [False], [(0, 0)], [1.0])

    def test_readonly_classification_and_barrier_soundness(self):
        """Codegen, mutating flags (--fix/--write), and gen-* without --check stay barriers."""
        scripts = {
            "protocol:codegen": "bun scripts/pane-protocol-codegen.ts",
            "check:safe": "python3 ../scripts/cmux-next/check-layers.py",
            "check:gen-checked": "python3 ../scripts/cmux-next/gen-layout-grid.py --check",
            "check:gen-mutating": "python3 ../scripts/cmux-next/gen-layout-grid.py",
            "check:fix-flag": "oxlint . --fix",
            "check:redir": "python3 check.py > out.txt",
        }
        self.assertFalse(RCP.is_readonly_piece("bun run protocol:codegen", scripts))
        self.assertTrue(RCP.is_readonly_piece("bun run check:safe", scripts))
        self.assertTrue(RCP.is_readonly_piece("bun run check:gen-checked", scripts))
        self.assertFalse(RCP.is_readonly_piece("bun run check:gen-mutating", scripts))
        self.assertFalse(RCP.is_readonly_piece("bun run check:fix-flag", scripts))
        self.assertFalse(RCP.is_readonly_piece("bun run check:redir", scripts))
        self.assertTrue(RCP.is_readonly_piece("vp fmt --check", scripts))
        self.assertTrue(RCP.is_readonly_piece("vp lint", scripts))
        self.assertTrue(RCP.is_readonly_piece("vp check --no-fmt --no-lint", scripts))
        self.assertFalse(RCP.is_readonly_piece("vp fmt --write", scripts))
        self.assertFalse(RCP.is_readonly_piece("echo arbitrary", scripts))

    def test_cpm_beats_naive_declaration_order_when_long_poles_sit_at_tail(self):
        """Discrete-event simulation proves CPM beats naive declaration order on tail-heavy DAGs."""
        scripts = {
            "protocol:codegen": "true",
            **{f"check:fast-{i}": "true" for i in range(6)},
            "check:slow-a": "true",
            "check:slow-b": "true",
        }
        piece_list = [
            "bun run protocol:codegen",
            *[f"bun run check:fast-{i}" for i in range(6)],
            "bun run check:slow-a",
            "bun run check:slow-b",
        ]
        barriers, edges = RCP.build_dag(piece_list, scripts)
        durations = [1.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 20.0, 18.0]
        nodes, lb, _ = RCP.compute_cpm(piece_list, barriers, edges, durations)
        self.assertEqual(lb, 21.0)
        cpm_wall = RCP.simulate_makespan(nodes, jobs=3, use_cpm_priority=True)
        naive_wall = RCP.simulate_makespan(nodes, jobs=3, use_cpm_priority=False)
        self.assertEqual(cpm_wall, 23.0)
        self.assertEqual(naive_wall, 29.0)
        self.assertLess(cpm_wall, naive_wall)

    def test_barrier_precedence_and_critical_first_dispatch_at_runtime(self):
        """Runtime execution: barrier completes before checks; longest-pole dispatches before short checks."""
        with tempfile.TemporaryDirectory(prefix="cpm-exec-") as td:
            pkg = Path(td)
            log = pkg / "events.log"
            bin_dir = pkg / "node_modules" / ".bin"
            bin_dir.mkdir(parents=True)
            bun_shim = bin_dir / "bun"
            bun_shim.write_text(
                "#!/usr/bin/env python3\n"
                "import json, subprocess, sys\n"
                "name = sys.argv[2]\n"
                "cmd = json.loads(open('package.json').read())['scripts'][name]\n"
                "sys.exit(subprocess.run(cmd, shell=True).returncode)\n",
                encoding="utf-8",
            )
            bun_shim.chmod(0o755)
            scripts = {
                "protocol:codegen": f"python3 -c \"open('{log}', 'a').write('codegen_done\\n')\"",
                "check:short": f"python3 -c \"open('{log}', 'a').write('short\\n')\"",
                "check:long": f"python3 -c \"open('{log}', 'a').write('long\\n')\"",
                "check:pieces": "bun run protocol:codegen && bun run check:short && bun run check:long",
            }
            (pkg / "package.json").write_text(json.dumps({"scripts": scripts}), encoding="utf-8")
            timings_path = pkg / "timings.json"
            timings_path.write_text(json.dumps({
                "bun run protocol:codegen": 0.1,
                "bun run check:short": 0.5,
                "bun run check:long": 50.0,
            }), encoding="utf-8")

            proc = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "--timings", str(timings_path), "-j", "1"],
                cwd=pkg,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            events = log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(events, ["codegen_done", "long", "short"])
            saved = json.loads(timings_path.read_text(encoding="utf-8"))
            self.assertIn("bun run check:long", saved)

    def test_plan_json_cli_output(self):
        """--plan --json outputs valid CPM metrics without executing commands."""
        with tempfile.TemporaryDirectory(prefix="cpm-plan-") as td:
            pkg = Path(td)
            marker = pkg / "should-not-exist"
            scripts = {
                "protocol:codegen": f"touch {marker}",
                "check:a": f"touch {marker}",
                "check:b": f"touch {marker}",
                "check:pieces": "bun run protocol:codegen && bun run check:a && bun run check:b",
            }
            (pkg / "package.json").write_text(json.dumps({"scripts": scripts}), encoding="utf-8")
            proc = subprocess.run(
                [sys.executable, "-I", str(SCRIPT), "--plan", "--json", "-j", "2"],
                cwd=pkg,
                capture_output=True,
                text=True,
                timeout=30,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertFalse(marker.exists())
            data = json.loads(proc.stdout)
            self.assertEqual(data["pieces"], 3)
            self.assertEqual(data["edges"], 2)
            self.assertEqual(data["critical_path"][0], "bun run protocol:codegen")


if __name__ == "__main__":
    unittest.main()
