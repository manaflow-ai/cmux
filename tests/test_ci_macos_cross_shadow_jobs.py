#!/usr/bin/env python3
"""The macOS cross-compile shadow jobs stay compare-only.

MACOS-CROSS-COMPILE-ON-LINUX builds macOS artifacts on Linux beside the Mac
builds and compares them (scripts/ci/macos-cross.sh). Until the comparison has
been clean for three publishes, a shadow job must never change a publication:
no other job may need it, a red comparison must not fail the run, and it holds
no write permission and no secret.
"""
from __future__ import annotations

import os
import re
import subprocess
import tempfile
import unittest
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import workflow_jobs  # noqa: E402

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = ROOT / ".github" / "workflows"
SHADOWS = [
    # (workflow file, shadow job id, the job whose output it compares)
    ("cmux-tui-artifacts.yml", "macos-cross-shadow", "publish"),
    # The x86_64 run-time half runs the shadow job's binaries under Rosetta on an Apple silicon Mac.
    ("cmux-tui-artifacts.yml", "macos-cross-runtime-x86_64", "macos-cross-shadow"),
    ("app-ffi-release.yml", "macos-cross-shadow", "build"),
]
JOB_HEADER = re.compile(r"^  ([A-Za-z0-9_-]+):\s*(?:#.*)?$", re.M)


def jobs(text: str) -> dict[str, str]:
    """Job id -> its block, from the top-level `jobs:` mapping."""
    body = text[text.index("\njobs:\n") + len("\njobs:\n"):]
    headers = list(JOB_HEADER.finditer(body))
    return {m.group(1): body[m.start():headers[i + 1].start() if i + 1 < len(headers) else len(body)]
            for i, m in enumerate(headers)}


def needs(block: str) -> set[str]:
    m = re.search(r"^    needs:\s*(.+)$", block, re.M)
    if not m:
        return set()
    return {n.strip() for n in m.group(1).strip("[] ").split(",") if n.strip()}


def ordering_only(block: str, shadow: str) -> bool:
    condition = re.search(r"^    if:\s*(.+)$", block, re.M)
    return (condition is not None
            and re.match(r"\$\{\{\s*(always\(\)|!cancelled\(\))\s*&&", condition.group(1)) is not None
            and f"needs.{shadow}." not in block
            and not re.search(rf"needs\[\s*['\"]{re.escape(shadow)}['\"]\s*\]", block))


class ShadowJobTests(unittest.TestCase):
    def test_every_shadow_job_is_compare_only(self) -> None:
        for workflow, shadow, compared in SHADOWS:
            with self.subTest(workflow=workflow, shadow=shadow):
                text = (WORKFLOWS / workflow).read_text(encoding="utf-8")
                all_jobs = jobs(text)
                self.assertIn(shadow, all_jobs, f"{workflow} has no {shadow} job")
                block = all_jobs[shadow]
                self.assertIn(compared, needs(block), f"{workflow}:{shadow} must run after {compared}")
                self.assertRegex(block, r"(?m)^    continue-on-error: true$")
                permissions = re.search(r"(?m)^    permissions:\n((?:      [a-z-]+: [a-z]+\n)+)", block)
                self.assertIsNotNone(permissions, f"{workflow}:{shadow} must declare its permissions")
                self.assertEqual(permissions.group(1).split(), ["contents:", "read"])
                self.assertEqual(workflow_jobs.secret_names(block), set())
                self.assertEqual(workflow_jobs.secret_names(workflow_jobs.jobs(text)[shadow]), set())
                self.assertNotRegex(block, r"(?m)^    environment:")
                # Only another compare-only shadow job may need a shadow job.
                shadows = {job for wf, job, _ in SHADOWS if wf == workflow}
                # A job may still order itself after a shadow job when it runs
                # whatever the shadow's result (`if: ${{ always() && ...` or `!cancelled() &&`) and
                # never reads it: cmux-tui-artifacts' notify-unpublished-tree
                # waits so it ends the run (cx-urd.26).
                dependents = sorted(job for job, other in all_jobs.items()
                                    if shadow in needs(other) and job not in shadows
                                    and not ordering_only(other, shadow))
                self.assertEqual(dependents, [], f"{workflow}: {dependents} must not need {shadow}")

    def test_shadow_jobs_run_the_shared_script(self) -> None:
        for workflow, shadow, compared in SHADOWS:
            if compared not in {"publish", "build"}:
                continue  # the run-time half builds nothing
            with self.subTest(workflow=workflow):
                block = jobs((WORKFLOWS / workflow).read_text(encoding="utf-8"))[shadow]
                self.assertIn("scripts/ci/macos-cross.sh", block)
                self.assertIn("python3 tests/test_ci_macho_parity.py", block)
                # The sysroot is Zig's darwin stub: it must be the Zig the
                # ghostty-next manifest sets (pin run 37589232394 got another).
                self.assertRegex(block, r"GHOSTTY_ZIG_SOURCE: ghostty-next\n(?:.*\n){0,4}.*ghostty-zig-version\.sh")


class CargoGroupBinsTests(unittest.TestCase):
    """Each cargo-groups.sh group names the binaries its command builds.

    cargo-groups.sh copies only the named binaries out of the group's own target directory: a group
    named "acpmux" whose command built `--bin acpmux-standalone` failed cold ("no binary acpmux")
    and, warm, copied a stale acpmux (review of cmux #43832).
    """

    def test_macos_cross_all_groups_name_their_bins(self) -> None:
        text = (ROOT / "scripts/ci/macos-cross.sh").read_text(encoding="utf-8")
        lines = re.findall(r'^\s+"[^"]+" "cd \$\(q [^\n]*$', text, re.M)
        self.assertGreaterEqual(len(lines), 8, "the cmd_all group list moved: update this parser")
        for line in lines:
            names = set(re.match(r'\s+"([^"]+)"', line).group(1).split())
            bins = set(re.findall(r"--bin ([\w-]+)", line))
            with self.subTest(group=" ".join(sorted(names))):
                self.assertTrue(bins <= names, f"builds {sorted(bins - names)} but does not name them")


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
        workflow = (WORKFLOWS / "cmux-tui-build-package.yml").read_text(encoding="utf-8")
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
            self.assertIn(clause, self.step_env.partition("RC_INTEL_OWNED_CROSS:")[2])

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
