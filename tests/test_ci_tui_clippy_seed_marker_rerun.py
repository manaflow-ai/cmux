"""The cmux-tui compile step's -j1 rerun after a SIGKILL lints `--workspace` over the base seed, as the first pass did.

Job 141608623019 (#68584, 2026-11-30): the first pass consumed the seed marker, so the -j1 rerun linted `-p`, rebuilt
135 units with other dependency features than the seed, and hit the step's 25-min cap.
"""
from __future__ import annotations

import importlib.util
import os
import pathlib
import tempfile
import unittest
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPT = ROOT / ".github/scripts/cmux-tui-clippy-changed.py"
WORKFLOW = ROOT / ".github/workflows/cmux-next-fast-gates.yml"


def load():
    spec = importlib.util.spec_from_file_location("cmux_tui_clippy_changed_marker", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class SeedMarkerRerun(unittest.TestCase):
    def setUp(self):
        self.mod = load()
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.marker = pathlib.Path(self.tmp.name) / self.mod.SEED_MARKER
        self.marker.write_text("seed\n")

    def scope(self, keep: str | None):
        env = {"CARGO_TARGET_DIR": self.tmp.name}
        if keep is not None:
            env["CMUX_CLIPPY_SEED_MARKER_KEEP"] = keep
        with mock.patch.dict(os.environ, env, clear=False):
            if keep is None:
                os.environ.pop("CMUX_CLIPPY_SEED_MARKER_KEEP", None)
            return self.mod.seeded_scope(["-p", "acpmux"], [])

    def test_the_kept_marker_gives_the_rerun_workspace_too(self):
        self.assertEqual(self.scope("1"), ["--workspace"])
        self.assertTrue(self.marker.is_file())
        self.assertEqual(self.scope("1"), ["--workspace"])

    def test_without_keep_one_run_consumes_the_marker(self):
        self.assertEqual(self.scope(None), ["--workspace"])
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.scope(None), ["-p", "acpmux"])

    def test_the_step_keeps_the_marker_for_both_passes_and_drops_it_after(self):
        # A memory kill ends the first pass's step (killed=true) and the -j1 pass runs in the next step: each step
        # keeps the marker through its pass and drops it after; the killed first pass leaves it for the -j1 pass.
        text = WORKFLOW.read_text()

        def step(name):
            body = text[text.index(f"- name: {name}"):]
            return body[:body.index("\n      - name:", 1)]

        first = step("Compile the changed cmux-tui crates and their dependents")
        keep = first.index("export CMUX_CLIPPY_SEED_MARKER_KEEP=1")
        run = first.index("python3 .github/scripts/cmux-tui-clippy-changed.py")
        killed = first.index('echo "killed=true" >> "$GITHUB_OUTPUT"')
        drop = first.index(f'rm -f -- "$CLIPPY_SEED_DIR/{self.mod.SEED_MARKER}"')
        self.assertLess(keep, run)
        self.assertLess(run, killed)
        self.assertLess(killed, drop)

        serial = step("Finish the compile at -j1 after a memory kill")
        self.assertIn("steps.compile.outputs.killed == 'true'", serial)
        keep = serial.index("export CMUX_CLIPPY_SEED_MARKER_KEEP=1")
        rerun = serial.index("CARGO_BUILD_JOBS=1 python3 .github/scripts/cmux-tui-clippy-changed.py")
        drop = serial.index(f'rm -f -- "$CLIPPY_SEED_DIR/{self.mod.SEED_MARKER}"')
        self.assertLess(keep, rerun)
        self.assertLess(rerun, drop)

if __name__ == "__main__":
    unittest.main()
