#!/usr/bin/env python3
"""scripts/ci/cmux-next-daemon-tests.sh retries what a retry can fix, and only that.

Job 141050286394 (cmux-tui artifacts run 46168107258, 2026-11-28): the test compile failed on
error[E0063] (a test initializer missing a new field), the script retried it twice at fewer jobs, and
the step hit its 65-minute limit. The same source fails the same way, so a rustc error ends the run on
its first attempt; a SIGKILLed rustc (out of memory) still retries at half the jobs. A test failure and any
failure it cannot name are terminal too; only a Cargo fetch failure, a SIGKILL or a full disk retries.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "cmux-next-daemon-tests.sh"

COMPILE_ERROR = """\
error[E0063]: missing field `same_build_installed` in initializer of `host_update::UpdateOptions`
    --> crates/acpmux/src/cli/host_update_tests.rs:1058:34
error: could not compile `acpmux` (lib test) due to 1 previous error
"""
SIGKILL = """\
error: could not compile `cmux-tui-core` (lib test)

Caused by:
  process didn't exit successfully: `rustc --crate-name cmux_tui_core` (signal: 9, SIGKILL: kill)
"""


class RetryTests(unittest.TestCase):
    def run_script(
        self, cargo_output: str, *, mem_available_gib: int | None = None, cores: int = 8
    ) -> tuple[subprocess.CompletedProcess[str], list[str]]:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp) / "repo"
            (repo / "cmux-tui").mkdir(parents=True)
            (repo / "scripts" / "ci").mkdir(parents=True)
            (repo / "scripts" / "cmux-next").mkdir(parents=True)
            shutil.copy(SCRIPT, repo / "scripts" / "ci" / SCRIPT.name)
            packages = repo / "scripts" / "ci" / "cmux-next-daemon-test-packages.sh"
            packages.write_text("#!/usr/bin/env bash\necho -p acpmux\n", encoding="utf-8")
            packages.chmod(0o755)
            # Not a stale Cargo.lock: the lock explainer finds nothing to name.
            (repo / "scripts" / "cmux-next" / "cargo-locks.py").write_text("import sys\nsys.exit(1)\n", encoding="utf-8")
            subprocess.run(["git", "init", "-q", str(repo)], check=True)

            bin_dir = Path(tmp) / "bin"
            bin_dir.mkdir()
            calls = Path(tmp) / "calls"
            output = Path(tmp) / "cargo-output"
            output.write_text(cargo_output, encoding="utf-8")
            cargo = bin_dir / "cargo"
            cargo.write_text(
                f'#!/usr/bin/env bash\necho "jobs=${{CARGO_BUILD_JOBS:-}}" >> "{calls}"\ncat "{output}"\nexit 101\n',
                encoding="utf-8",
            )
            cargo.chmod(0o755)
            sleep = bin_dir / "sleep"
            sleep.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
            sleep.chmod(0o755)

            env = dict(os.environ)
            env["PATH"] = f"{bin_dir}{os.pathsep}{env['PATH']}"
            env["RUNNER_TEMP"] = tmp
            if mem_available_gib is None:
                env["CARGO_BUILD_JOBS"] = "4"
            else:
                # A whole VM with no memory.max: the budget is MemAvailable, the cores a fake getconf's.
                env.pop("CARGO_BUILD_JOBS", None)
                getconf = bin_dir / "getconf"
                getconf.write_text(f"#!/usr/bin/env bash\necho {cores}\n", encoding="utf-8")
                getconf.chmod(0o755)
                proc_cgroup = Path(tmp) / "proc-cgroup"
                proc_cgroup.write_text("0::/runner.service\n", encoding="utf-8")
                (Path(tmp) / "cg" / "runner.service").mkdir(parents=True)
                (Path(tmp) / "cg" / "runner.service" / "memory.max").write_text("max\n", encoding="utf-8")
                meminfo = Path(tmp) / "meminfo"
                kb = mem_available_gib * 1048576
                meminfo.write_text(f"MemTotal: {kb} kB\nMemAvailable: {kb} kB\n", encoding="utf-8")
                env["CARGO_GROUPS_CGROUP_ROOT"] = str(Path(tmp) / "cg")
                env["CARGO_GROUPS_PROC_CGROUP"] = str(proc_cgroup)
                env["CARGO_GROUPS_MEMINFO"] = str(meminfo)
            result = subprocess.run(
                ["bash", str(repo / "scripts" / "ci" / SCRIPT.name)],
                cwd=repo,
                env=env,
                capture_output=True,
                text=True,
                timeout=60,
            )
            return result, calls.read_text(encoding="utf-8").split()

    def test_a_compile_error_fails_on_the_first_attempt(self) -> None:
        result, calls = self.run_script(COMPILE_ERROR)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["jobs=4"])
        self.assertIn("does not compile", result.stderr)

    def test_a_sigkilled_rustc_still_retries_at_half_the_jobs(self) -> None:
        result, calls = self.run_script(SIGKILL)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["jobs=4", "jobs=2", "jobs=1"])
        self.assertIn("failed after 3 attempts", result.stderr)

    def test_an_assertion_failure_fails_on_the_first_attempt(self) -> None:
        # cmux#52064's rule, which the move into this script (cmux#51800) dropped: a completed test failure is
        # terminal, even when its log also names a fetch word.
        result, calls = self.run_script("error: failed to download\nthread 'cmux_next_x' panicked\n"
                                        "test result: FAILED. 4 passed; 1 failed\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["jobs=4"])
        self.assertIn("not a Cargo fetch failure", result.stderr)

    def test_an_unknown_failure_fails_on_the_first_attempt(self) -> None:
        result, calls = self.run_script("something odd\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["jobs=4"])

    def test_a_fetch_failure_retries_three_times(self) -> None:
        result, calls = self.run_script("warning: spurious network error (2 tries remaining): Could not resolve host\n")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(calls, ["jobs=4", "jobs=4", "jobs=4"])
        self.assertIn("failed after 3 attempts", result.stderr)

    def test_a_vm_short_of_two_giants_keeps_one_giants_memory_aside(self) -> None:
        # Job 141276173202 (run 46240504017, 2026-11-29): 28 GiB and 8 cores ran 7 jobs, the acpmux lib test
        # rustc beside six others, and the kernel SIGKILLed it (peak 25.0 GiB). One job is the giant's 16 GiB;
        # the other 12 GiB hold 3 more at 4 GiB each.
        result, calls = self.run_script(COMPILE_ERROR, mem_available_gib=28)
        self.assertEqual(calls, ["jobs=4"])
        self.assertIn("one giant's 16 GiB kept aside", result.stdout)
        self.assertIn("compile one at a time", result.stdout)

    def test_memory_for_two_giants_keeps_its_jobs(self) -> None:
        result, calls = self.run_script(COMPILE_ERROR, mem_available_gib=64, cores=32)
        self.assertEqual(calls, ["jobs=16"])
        self.assertNotIn("compile one at a time", result.stdout)

    def test_a_slot_below_one_giant_sizes_from_the_whole_budget(self) -> None:
        result, calls = self.run_script(COMPILE_ERROR, mem_available_gib=14)
        self.assertEqual(calls, ["jobs=3"])


if __name__ == "__main__":
    unittest.main()
