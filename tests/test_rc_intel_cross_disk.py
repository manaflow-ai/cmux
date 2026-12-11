"""Exercise the actual RC cross-build disk guard before any compile."""
import os
from pathlib import Path
import subprocess
import tempfile
import unittest


WORKFLOW = Path(__file__).resolve().parents[1] / ".github/workflows/cmux-tui-build-package.yml"


class RcIntelCrossDiskTests(unittest.TestCase):
    def setUp(self):
        self.work = tempfile.TemporaryDirectory(prefix="intel rc disk ")
        self.addCleanup(self.work.cleanup)
        self.root = Path(self.work.name)
        for subdir in ("bin", "checkout", "rust temp"):
            (self.root / subdir).mkdir()
        fake_df = self.root / "bin/df"
        fake_df.write_text(
            '#!/bin/bash\nprintf "Avail IFree\\n"\n'
            'case "${@: -1}" in\n'
            '  "$TMPDIR") printf "%s\\n" "$TEMP_ROW";;\n'
            '  "$XC_CARGO_TARGET_DIR") printf "%s\\n" "$TARGET_ROW";;\n'
            '  "$(dirname "$XC_CARGO_TARGET_DIR")") printf "%s\\n" "$PARENT_ROW";;\n'
            '  /) printf "155189248 100000\\n";;\n'
            '  *) exit 2;;\n'
            'esac\n'
        )
        fake_df.chmod(0o755)
        workflow = WORKFLOW.read_text()
        step = workflow.split("- name: Build the macOS binaries on Linux (no Apple SDK)", 1)[1]
        self.step_env = step.split("shell: bash", 1)[0]
        self.guard = step.split("          set -euo pipefail\n", 1)[1].split(
            "          unset CMUX_GHOSTTY_SRC\n", 1
        )[0]

    def run_guard(self, *, enabled="true", parent="62914560 40000",
                  temp="4194304 60000", target="62914560 40000"):
        env = dict(os.environ, RC_INTEL_OWNED_CROSS=enabled, PARENT_ROW=parent, TEMP_ROW=temp,
                   TARGET_ROW=target, TMPDIR=str(self.root / "rust temp"),
                   XC_CARGO_TARGET_DIR=str(self.root / "checkout/target"))
        env["PATH"] = f"{self.root / 'bin'}:{env['PATH']}"
        return subprocess.run(["bash", "-c", "set -euo pipefail\n" + self.guard + "\necho compile"],
                              env=env, capture_output=True, text=True, check=False, timeout=5)

    def test_scope_is_owned_intel_rc_and_dry_runs(self):
        for clause in ("Linux", "self-hosted", "x86_64-apple-darwin", "refs/heads/rc/",
                       "refs/heads/rc-dry/", "manaflow-ai/cmux"):
            self.assertIn(clause, self.step_env.split("RC_INTEL_OWNED_CROSS:", 1)[1])

    def test_incident_7_gib_slot_is_refused_despite_148_gib_on_root(self):
        result = self.run_guard(parent="7340032 100000")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Cargo target", result.stderr)
        self.assertNotIn("compile", result.stdout)

    def test_compiler_temp_inode_exhaustion_is_refused(self):
        result = self.run_guard(temp="4194304 0")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("compiler temp", result.stderr)

    def test_compiler_temp_with_too_few_bytes_is_refused(self):
        self.assertNotEqual(self.run_guard(temp="3145727 60000").returncode, 0)

    def test_available_space_is_measured_on_existing_target_path(self):
        (self.root / "checkout/target").mkdir()
        result = self.run_guard(target="7340032 100000")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checkout/target", result.stderr)

    def test_unreadable_sample_does_not_pass(self):
        self.assertNotEqual(self.run_guard(parent="unknown unknown").returncode, 0)

    def test_exact_floors_pass(self):
        result = self.run_guard(parent="10485760 1", temp="3145728 1")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("compile", result.stdout)

    def test_other_lanes_do_not_use_the_gate(self):
        result = self.run_guard(enabled="false", parent="0 0", temp="0 0")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "compile\n")


if __name__ == "__main__":
    unittest.main()
