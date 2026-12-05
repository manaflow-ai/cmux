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

    def test_planning_reads_the_seed_without_changing_it(self):
        scope_marker = self.marker.with_name(self.mod.SEED_SCOPE)
        with mock.patch.dict(os.environ, {"CARGO_TARGET_DIR": self.tmp.name}):
            args = self.mod.seeded_scope(["-p", "acpmux"], [], consume=False)
        self.assertEqual(args, ["--workspace"])
        self.assertTrue(self.marker.is_file())
        self.assertFalse(scope_marker.exists())

    def test_only_a_complete_clean_check_emits_the_planned_scope(self):
        root = pathlib.Path(self.tmp.name)
        output = root / "output"
        size = root / "size"
        names = root / "names"
        args = ["--repo", str(root), "--base", "base", "--lints-on-changed-lines", "--receipt-scope"]
        good = self.mod.ClippyRun(0, [], None, [], 0, 0)
        lint_only = self.mod.ClippyRun(1, [], None, [], 0, 1)
        workspace = {"acpmux": "acpmux", "other": "other"}
        with (mock.patch.dict(os.environ, {"GITHUB_OUTPUT": str(output), "CARGO_TARGET_DIR": self.tmp.name,
                                           "CMUX_CLIPPY_SEED_MARKER_KEEP": "0"}),
              mock.patch.object(self.mod.fmt_changed, "packages", return_value=set()),
              mock.patch.object(self.mod.fmt_changed, "changed", return_value=[]),
              mock.patch.object(self.mod.fmt_changed, "touched", return_value={"acpmux"}),
              mock.patch.object(self.mod.fmt_changed, "manifest_dirs", return_value=set()),
              mock.patch.object(self.mod, "workspace_of", return_value=(workspace, {}, {}, {}, {}, {})),
              mock.patch.object(self.mod, "changed_line_lints", return_value=0),
              mock.patch.object(self.mod, "run_split", side_effect=[good, lint_only])):
            self.assertEqual(self.mod.main([*args, "--size-out", str(size), "--selected-out", str(names)]), 0)
            planned = output.read_text()
            self.assertRegex(planned, r"^receipt_scope=[0-9a-f]{64}\n$")
            self.assertEqual(names.read_text().splitlines(), ["acpmux", "other"])
            self.assertTrue(self.marker.is_file())
            output.write_text("")
            self.assertEqual(self.mod.main(args), 0)
            self.assertEqual(output.read_text(), planned)
            self.assertFalse(self.marker.exists())
            self.marker.write_text("seed\n")
            output.write_text("")
            self.assertEqual(self.mod.main(args), 0)
            self.assertEqual(output.read_text(), "")
        self.assertEqual(self.scope(None), ["-p", "acpmux"])

    def test_the_step_keeps_the_marker_for_both_passes_and_drops_it_after(self):
        # The -j1 pass is its own step (compile-serial) since 2026-11-30; both steps keep the marker, each drops it.
        text = WORKFLOW.read_text()

        def step(name):
            body = text[text.index(f"- name: {name}"):]
            return body[:body.index("\n      - name:", 1)]

        first = step("Compile the changed cmux-tui crates and their dependents")
        serial = step("Finish the compile at -j1 after a memory kill")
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
