"""cmux-next fast gates' cmux-tui compile runs wide and retries narrow only after a kill.

At one rustc per 16 GiB for the whole run (1 job in a 25 GiB pool slot, #68707), an acpmux change's ten-package
compile ran past the step's 25-min cap on every attempt (jobs 141533484341, 141535966918). The run now goes at
6 GiB a job, and a run whose compiler the kernel killed reruns once at CMUX_TUI_CLIPPY_KILL_RETRY_JOBS.
"""

from __future__ import annotations

import importlib.util
import os
import pathlib
import sys
import unittest
from unittest import mock

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"
SCRIPT = ROOT / ".github/scripts/cmux-tui-clippy-changed.py"
STEP = "Compile the changed cmux-tui crates and their dependents"


def load():
    sys.path.insert(0, str(SCRIPT.parent))
    spec = importlib.util.spec_from_file_location("cmux_tui_clippy_changed_kill_retry", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(module)
    return module


class KillRetryJobsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.mod = load()

    def jobs(self, **env: str) -> str:
        with mock.patch.dict(os.environ, env, clear=False):
            for name in ("CMUX_TUI_CLIPPY_KILL_RETRY_JOBS", "CARGO_BUILD_JOBS"):
                if name not in env:
                    os.environ.pop(name, None)
            return self.mod.kill_retry_jobs()

    def test_a_narrower_count_retries(self) -> None:
        self.assertEqual(self.jobs(CMUX_TUI_CLIPPY_KILL_RETRY_JOBS="1", CARGO_BUILD_JOBS="4"), "1")

    def test_no_retry_when_unset_or_not_narrower(self) -> None:
        self.assertEqual(self.jobs(CARGO_BUILD_JOBS="4"), "")
        self.assertEqual(self.jobs(CMUX_TUI_CLIPPY_KILL_RETRY_JOBS="4", CARGO_BUILD_JOBS="4"), "")
        self.assertEqual(self.jobs(CMUX_TUI_CLIPPY_KILL_RETRY_JOBS="0", CARGO_BUILD_JOBS="4"), "")
        self.assertEqual(self.jobs(CMUX_TUI_CLIPPY_KILL_RETRY_JOBS="x", CARGO_BUILD_JOBS="4"), "")

    def test_the_kill_parser_names_the_units_the_retry_follows(self) -> None:
        text = [
            "error: could not compile `acpmux` (lib test)\n",
            "Caused by:\n",
            "  process didn't exit successfully: `rustc ...` (signal: 9, SIGKILL: kill)\n",
        ]
        self.assertEqual(self.mod.killed_units(text), ["SIGKILL", "acpmux (lib test)"])


class WorkflowSizingTest(unittest.TestCase):
    def test_the_step_goes_wide_and_sets_the_narrow_retry(self) -> None:
        steps = yaml.safe_load(WORKFLOW.read_text(encoding="utf-8"))["jobs"]["compile-rust"]["steps"]
        run = next(item for item in steps if item.get("name") == STEP)["run"]
        self.assertIn('--gib-per-job "${CMUX_TUI_COMPILE_GIB_PER_JOB:-6}"', run)
        self.assertIn('CMUX_TUI_CLIPPY_KILL_RETRY_JOBS="$(env -u CARGO_BUILD_JOBS bash scripts/ci/cargo-mem-jobs.sh '
                      '--gib-per-job "${CMUX_TUI_COMPILE_GIB_PER_RUSTC:-16}"', run)

    def test_the_script_reads_the_retry_count(self) -> None:
        self.assertIn('"CMUX_TUI_CLIPPY_KILL_RETRY_JOBS"', SCRIPT.read_text(encoding="utf-8"))


if __name__ == "__main__":
    unittest.main()
