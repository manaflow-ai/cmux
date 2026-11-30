#!/usr/bin/env python3
"""scripts/ci/fast_compile_affected.py: which TS and cargo workspaces a change reaches, and that only a red the
pull request adds fails (Leo, 2026-11-29: "compile breaking logic needs to be part of fast-guards absolutely")."""
from __future__ import annotations

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("fast_compile_affected", ROOT / "scripts/ci/fast_compile_affected.py")
mod = importlib.util.module_from_spec(spec)
assert spec.loader
sys.modules["fast_compile_affected"] = mod
spec.loader.exec_module(mod)


class Route(unittest.TestCase):
    def test_routes_each_workspace_by_its_files(self):
        self.assertEqual(mod.affected(["mux/src/a.ts"]), ["mux"])
        self.assertEqual(mod.affected(["web/app/page.tsx", "cmux-screen/src/main.rs"]), ["web", "cmux-screen"])
        self.assertEqual(mod.affected(["backend/bun.lock"]), ["backend/db"])
        self.assertEqual(mod.affected(["services/iroh-relay-minter/Cargo.lock"]), ["services/iroh-relay-minter"])

    def test_docs_and_other_trees_reach_nothing(self):
        self.assertEqual(mod.affected(["mux/README.md", "webviews/src/x.ts", "cmux-tui/crates/a/src/lib.rs"]), [])
        # A sibling whose name only starts like a workspace is not it.
        self.assertEqual(mod.affected(["muxer/a.ts", "website/a.ts"]), [])

    def test_the_shared_cargo_config_reaches_every_cargo_workspace(self):
        self.assertEqual(mod.affected([".cargo/config.toml"]),
                         ["cmux-screen", "Native/DiffSidecar", "services/iroh-relay-minter"])

    def test_every_workspace_exists_with_its_compile_entry(self):
        for ws in mod.WORKSPACES:
            with self.subTest(ws=ws.name):
                root = ROOT / ws.root
                if ws.kind == "cargo":
                    self.assertTrue((root / "Cargo.toml").is_file())
                else:
                    self.assertIn('"typecheck"', (root / "package.json").read_text())


class Check(unittest.TestCase):
    """A fake workspace kind whose compile is `sh check.sh`: red on the merge only, and red at the base too."""

    def run_case(self, base_red: bool) -> int:
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True)
            git("init", "-q")
            git("config", "user.email", "t@t"); git("config", "user.name", "t")
            (repo / "w").mkdir()
            (repo / "w/check.sh").write_text("exit 1\n" if base_red else "exit 0\n")
            git("add", "."); git("commit", "-qm", "base")
            base = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
            (repo / "w/check.sh").write_text("echo 'error: broken'; exit 1\n")
            git("commit", "-qam", "merge")
            fake = mod.Workspace("w", "w/", "sh")
            old_ws, old_cmd = mod.WORKSPACES, mod.commands
            mod.WORKSPACES = (fake,)
            mod.commands = lambda ws: [("w", ["sh", "check.sh"])]
            try:
                return mod.check(repo, base, ["w"], None)
            finally:
                mod.WORKSPACES, mod.commands = old_ws, old_cmd

    def test_a_red_the_change_adds_fails(self):
        self.assertEqual(self.run_case(base_red=False), 1)

    def test_a_red_the_base_has_too_is_a_warning(self):
        self.assertEqual(self.run_case(base_red=True), 0)


if __name__ == "__main__":
    unittest.main()
