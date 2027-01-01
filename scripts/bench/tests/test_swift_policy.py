"""Offline only. Exercise the command users run and the report boundary."""
import itertools
import json
import os
import runpy
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

BENCH = Path(__file__).resolve().parents[1]
ROOT = BENCH.parents[1]
HARNESS = ROOT / "scripts/measure/swift_policy.py"
SHA = "a" * 40


def invoke(*args):
    return subprocess.run([sys.executable, BENCH / "cmux-bench", "swift-policy", "--build", SHA,
                           "--no-ledger", *args], cwd=ROOT, text=True, capture_output=True)


def plan():
    return json.loads(subprocess.check_output([sys.executable, HARNESS, "--plan"], text=True))


class PolicyTest(unittest.TestCase):
    def test_opt_in(self):
        result = invoke("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        for arg in ("--class exclusive --measurement", "--ref " + SHA, "--label bench",
                    "--arg=--fleet", "--display", "--timeout 1200"):
            self.assertIn(arg, result.stdout)
        self.assertIn("verify a healthy spare", invoke().stderr)
        env = dict(os.environ)
        env.pop("CMUX_CI_JOB_ID", None)
        refused = subprocess.run([sys.executable, HARNESS, "--fleet"], env=env, capture_output=True)
        self.assertIn(b"requires the fleet", refused.stderr)

    def test_interleaving(self):
        steps = plan()
        self.assertEqual(len(steps), 16)
        arms = {s["arm"] for s in steps}
        self.assertEqual(len(arms), 4)
        self.assertEqual(len({s["bundle"] for s in steps}), 4)
        self.assertEqual({tuple(s["flags"]) for s in steps},
                         {(opt,) + define for opt in ("-O", "-Osize")
                          for define in ((), ("-DCMUX_BLOCKING_CHECKS",))})
        order = [[s["arm"] for s in steps if s["round"] == r] for r in range(4)]
        for column in order + list(zip(*order)):
            self.assertEqual(set(column), arms)
        self.assertEqual({pair for row in order for pair in zip(row, row[1:])},
                         set(itertools.permutations(arms, 2)))

    def test_compiler_receipt(self):
        check = runpy.run_path(str(HARNESS))["verify_compilation"]
        item = plan()[2]
        log = "\n".join(f"/usr/bin/swiftc -module-name {name} -O -D CMUX_BLOCKING_CHECKS"
                        for name in ("Probe", "CmuxNextCompat"))
        self.assertEqual(check(log, item), ["CmuxNextCompat", "Probe"])
        for bad in ("", log.splitlines()[0], log + " -Osize", log.replace("CMUX_BLOCKING_CHECKS", "DEBUG")):
            with self.assertRaises(ValueError):
                check(bad, item)
        with self.assertRaises(ValueError):
            check(log, dict(item, round=1))
        self.assertEqual(check("", dict(item, round=1)), [])

    def test_report(self):
        rows = [dict(item, modules=["CmuxNextCompat", "Probe"] if item["round"] == 0 else [],
                     active=False, loop_ms=2, idle_pct=0, binary_bytes=20, app_bytes=30,
                     build_ms=100 if item["round"] == 0 else 5, window_ms=50, updates_ms=[1]*32)
                for item in plan()]
        report = dict(samples=rows, sha=SHA, job="fixture", swift="fixture", atomics="fixture",
                      sdk="fixture", chip="fixture", os="fixture")
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "report.json"

            def ingest():
                path.write_text(json.dumps(report))
                return invoke("--import", path, "--json")

            result = ingest()
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("warm_noop_ms", result.stdout)
            for field, wrong in (("modules", []), ("active", True), ("compiled", True), ("bundle", "com.cmuxterm.app"),
                                 ("flags", ["-Onone"]), ("window_ms", -1)):
                original = rows[0][field]
                rows[0][field] = wrong
                self.assertIn("invalid swift-policy report", ingest().stderr)
                rows[0][field] = original
            rows.pop()
            self.assertIn("incomplete run", ingest().stderr)


if __name__ == "__main__":
    unittest.main()
