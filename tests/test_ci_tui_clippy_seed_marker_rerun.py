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

    def test_both_passes_keep_the_seed_and_use_the_same_base_verdict(self):
        # The -j1 pass is its own step (compile-serial) since 2026-11-30; both steps keep the marker, each drops it.
        text = WORKFLOW.read_text()

        def step(name):
            body = text[text.index(f"- name: {name}"):]
            return body[:body.index("\n      - name:", 1)]

        first = step("Compile the changed cmux-tui crates and their dependents")
        serial = step("Finish the compile at -j1 after a memory kill")
        verdict = "CMUX_CLIPPY_BASE_VERDICT: ${{ steps.base-verdict.outputs.file }}"
        self.assertIn(verdict, first)
        self.assertIn(verdict, serial)
        drop = f'rm -f -- "$CLIPPY_SEED_DIR/{self.mod.SEED_MARKER}"'
        self.assertLess(first.index("export CMUX_CLIPPY_SEED_MARKER_KEEP=1"),
                        first.index("python3 .github/scripts/cmux-tui-clippy-changed.py"))
        self.assertLess(first.index('echo "killed=true"'), first.index(drop))
        self.assertLess(serial.index("export CMUX_CLIPPY_SEED_MARKER_KEEP=1"),
                        serial.index("CARGO_BUILD_JOBS=1 python3 .github/scripts/cmux-tui-clippy-changed.py"))
        self.assertLess(serial.index("CARGO_BUILD_JOBS=1 python3 .github/scripts/cmux-tui-clippy-changed.py"),
                        serial.index(drop))


if __name__ == "__main__":
    unittest.main()
