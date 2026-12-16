#!/usr/bin/env python3
"""fast-checks.yml puts scripts/ci/cargo-mem-clamp.sh first on PATH as `cargo`.

Run 47659653256 (2026-12-06): a dispatched command exported CARGO_BUILD_JOBS=4 in an 8 GiB elastic slot; that beat the
pool hook's memory-sized cargo config and the kernel SIGKILLed the acpmux rustc. The shim lowers the count to what the
memory holds (16 GiB a job: the acpmux lib alone peaks at 12.9 GiB) and never raises it.
"""
from __future__ import annotations

import os
import signal
import stat
import subprocess
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "cargo-mem-clamp.sh"
WORKFLOW = ROOT / ".github" / "workflows" / "fast-checks.yml"
GIB = 1073741824


class CargoMemClamp(unittest.TestCase):
    def run_shim(self, jobs, memory_gib, *, witness=False):
        with tempfile.TemporaryDirectory() as tmp:
            t = Path(tmp)
            shim, real = t / "shim", t / "real"
            shim.mkdir(); real.mkdir()
            (shim / "cargo").symlink_to(SCRIPT)
            fake = real / "cargo"
            fake.write_text('#!/bin/sh\necho "jobs=${CARGO_BUILD_JOBS-unset} args=$*"\n')
            fake.chmod(fake.stat().st_mode | stat.S_IXUSR)
            cg = t / "cg" / "slot"
            cg.mkdir(parents=True)
            (cg / "memory.max").write_text(f"{memory_gib * GIB}\n")
            (t / "proc").write_text("0::/slot\n")
            (t / "meminfo").write_text(f"MemAvailable: {80 * 1048576} kB\n")
            env = {"PATH": f"{shim}:{real}:/usr/bin:/bin", "CARGO_CLAMP_CGROUP_ROOT": str(t / "cg"),
                   "CARGO_CLAMP_PROC_CGROUP": str(t / "proc"), "CARGO_CLAMP_MEMINFO": str(t / "meminfo")}
            if jobs is not None:
                env["CARGO_BUILD_JOBS"] = str(jobs)
            if witness:
                # The Linux step installs the test-exit witness in front of the memory clamp.
                block = WORKFLOW.read_text().split("# >>> test-exit witness", 1)[1].split("# <<<", 1)[0]
                script = textwrap.dedent(block).split("WITNESS_SHIM = r'''", 1)[1].split("'''", 1)[0]
                bindir = t / "bin"
                bindir.mkdir()
                cargo = bindir / "cargo"
                cargo.write_text(script.replace("__NAME__", "cargo").replace("__DIR__", str(bindir)))
                cargo.chmod(0o755)
                exits = t / "test-exits"
                env.update(PATH=f"{bindir}:{env['PATH']}", FAST_CHECKS_TEST_EXITS=str(exits))
                fake.write_text(fake.read_text() + "exit 17\n")
                with subprocess.Popen(["cargo", "test", "--lib"], env=env, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, text=True, start_new_session=True) as proc:
                    try:
                        out, err = proc.communicate(timeout=5)
                    except subprocess.TimeoutExpired:
                        os.killpg(proc.pid, signal.SIGKILL)
                        proc.communicate()
                        self.fail("cargo test timed out with the witness and memory clamp on PATH")
                self.assertEqual(proc.returncode, 17, err)
                self.assertEqual(exits.read_text(), "17\tcargo test --lib\n")
                return out.strip(), err
            done = subprocess.run(["cargo", "clippy", "-p", "x"], env=env, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            return done.stdout.strip(), done.stderr

    def test_witness_records_failure_after_clamp(self):
        out, _ = self.run_shim(4, 8, witness=True)
        self.assertEqual(out, "jobs=1 args=test --lib")

    def test_lowers_to_memory(self):
        out, err = self.run_shim(4, 8)
        self.assertEqual(out, "jobs=1 args=clippy -p x")
        self.assertIn("cargo-mem-clamp: CARGO_BUILD_JOBS=4 lowered to 1", err)

    def test_keeps_a_count_the_memory_holds(self):
        self.assertEqual(self.run_shim(2, 32)[0], "jobs=2 args=clippy -p x")
        self.assertEqual(self.run_shim(4, 64)[0], "jobs=4 args=clippy -p x")

    def test_a_16_gib_slot_runs_one_rustc(self):
        # Run 47685331685: CARGO_BUILD_JOBS=2 in a 16 GiB slot; the acpmux lib rustc was OOM-killed at 11.6 GB beside
        # a second rustc.
        out, err = self.run_shim(2, 16)
        self.assertEqual(out, "jobs=1 args=clippy -p x")
        self.assertIn("lowered to 1", err)

    def test_never_raises_and_leaves_unset(self):
        self.assertEqual(self.run_shim(1, 64)[0], "jobs=1 args=clippy -p x")
        self.assertEqual(self.run_shim(None, 8)[0], "jobs=unset args=clippy -p x")

    def test_workflow_installs_it(self):
        text = WORKFLOW.read_text()
        self.assertIn("scripts/ci/cargo-mem-clamp.sh", text)
        self.assertIn("cargo-mem-clamp-bin", text)


if __name__ == "__main__":
    unittest.main()
