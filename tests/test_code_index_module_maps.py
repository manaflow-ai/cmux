#!/usr/bin/env python3
"""scripts/code-index/module_maps.py: one map per meaningful directory, from a small git repository."""
import gzip
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/code-index/module_maps.py"

FILES = {
    "Sources/FooKit/README.md": "# FooKit\n\nFooKit renders the [terminal grid](x.md) and owns its scroll state.\n\nMore.\n",
    "Sources/FooKit/FooView.swift": "//\n//  FooView.swift\n//  Created by X\n//\nimport AppKit\n\npublic final class FooView {}\nstruct Bar {}\n",
    "Sources/FooKit/Sub/Sub.swift": "/// Sub does sub things.\nenum Sub {}\n",
    "Sources/FooKit/Sub/Other.swift": "enum Other {}\n",
    "Tests/FooKitTests/FooKitTests.swift": "final class FooKitTests {}\n",
    "crate/src/lib.rs": "//! The crate's docs.\npub fn start() {}\npub struct App;\n",
    "crate/src/index.ts": "export function hello() {}\nexport const X = 1\n",
    "vendor/x/a.c": "x\n",
    "vendor/x/b.c": "y\n",
    "web/Assets.xcassets/a.swift": "struct A {}\n",
    "web/Assets.xcassets/b.swift": "struct B {}\n",
    ".github/CODEOWNERS": "/Sources/ @team-a\ncrate/ @team-crate\n",
}


def git(repo, *args, email="12+alice@users.noreply.github.com", name="Alice"):
    subprocess.run(["git", "-C", str(repo), "-c", f"user.email={email}", "-c", f"user.name={name}", *args],
                   check=True, capture_output=True)


class ModuleMapsTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()
        repo = Path(cls.tmp.name) / "repo"
        repo.mkdir()
        git(repo, "init", "-q")
        for rel, text in FILES.items():
            (repo / rel).parent.mkdir(parents=True, exist_ok=True)
            (repo / rel).write_text(text)
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "one")
        with (repo / "Sources/FooKit/FooView.swift").open("a") as f:
            f.write("// more\n")
        with (repo / "Tests/FooKitTests/FooKitTests.swift").open("a") as f:
            f.write("// more\n")
        git(repo, "commit", "-q", "-am", "two")
        with (repo / "Sources/FooKit/FooView.swift").open("a") as f:
            f.write("// again\n")
        git(repo, "commit", "-q", "-am", "three", email="bob@example.com", name="Bob")
        sha = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], check=True, capture_output=True,
                             text=True).stdout.strip()
        out = Path(cls.tmp.name) / "maps.json.gz"
        subprocess.run([sys.executable, str(SCRIPT), "generate", "--checkout", str(repo), "--sha", sha, "--repo",
                        "o/r", "--out", str(out)], check=True, capture_output=True)
        cls.data = json.loads(gzip.decompress(out.read_bytes()))
        cls.sha = sha

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def test_each_map_names_its_commit(self):
        self.assertEqual(self.data["sha"], self.sha)
        for d, m in self.data["maps"].items():
            self.assertIn(self.sha[:10], m["md"].splitlines()[0], d)

    def test_vendored_and_asset_dirs_get_no_map(self):
        maps = self.data["maps"]
        self.assertNotIn("vendor/x", maps)
        self.assertNotIn("web/Assets.xcassets", maps)
        self.assertIn("Sources/FooKit", maps)

    def test_purpose_entry_points_hot_files_owners_and_tests(self):
        md = self.data["maps"]["Sources/FooKit"]["md"]
        self.assertIn("purpose: FooKit renders the terminal grid and owns its scroll state.", md)
        self.assertIn("class FooView  FooView.swift:7", md)
        self.assertIn("hot (30d commits): FooView.swift 2", md)
        self.assertIn("CODEOWNERS @team-a", md)
        self.assertIn("recent: alice (1)", md)  # the root commit is no change: a shallow clone's boundary is one
        self.assertNotIn("Bob", md)  # no login for a plain email: authors are logins only
        self.assertIn("Tests/FooKitTests/FooKitTests.swift", md)
        self.assertIn("changed with (same commit, outside): Tests/FooKitTests/FooKitTests.swift 1", md)
        self.assertIn("- Sub/: Sub does sub things.", md)

    def test_doc_comment_and_crate_purpose(self):
        md = self.data["maps"]["crate/src"]["md"]
        self.assertIn("purpose: The crate's docs.", md)
        self.assertIn("CODEOWNERS @team-crate", md)
        self.assertNotIn("hot (", md)  # added in the root commit only
        self.assertIn("fn start  lib.rs:2", md)
        self.assertIn("function hello  index.ts:1", md)

    def test_maps_stay_short(self):
        for d, m in self.data["maps"].items():
            self.assertLessEqual(m["md"].count("\n"), 41, d)


    def test_declarations_multiline_swift_attributes_and_all_languages(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("module_maps_w1", SCRIPT)
        mm = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mm)

        swift_src = "@MainActor\npublic final class FooView {}\n@Observable\nstruct _Hidden {}\nactor Worker {}\n"
        self.assertEqual(mm.declarations(swift_src, "swift"), [(2, "class", "FooView"), (5, "actor", "Worker")])
        rust_src = "fn priv() {}\npub async fn serve() {}\npub(crate) struct State;\npub fn _priv() {}\n"
        self.assertEqual(mm.declarations(rust_src, "rust"), [(2, "fn", "serve"), (3, "struct", "State")])
        ts_src = "const x = 1;\nexport default async function run() {}\nexport interface Opts {}\n"
        self.assertEqual(mm.declarations(ts_src, "ts"), [(2, "function", "run"), (3, "interface", "Opts")])
        py_src = "def _helper(): pass\ndef public_fn(): pass\nclass Engine: pass\n"
        self.assertEqual(mm.declarations(py_src, "py"), [(2, "def", "public_fn"), (3, "class", "Engine")])

    def test_codeowners_last_rule_and_unowned_override(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("module_maps_w1_co", SCRIPT)
        mm = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mm)

        rules = mm.codeowners_rules("/Sources/ @team-a\n/Sources/Public/\n*.rs @rust-team\n")
        self.assertEqual(mm.codeowners_for(rules, "Sources/Foo"), ["@team-a"])
        self.assertEqual(mm.codeowners_for(rules, "Sources/Public"), [])
        self.assertEqual(mm.codeowners_for(rules, "Other"), [])

    def test_indexed_tests_and_index_decls_parity(self):
        import importlib.util
        spec = importlib.util.spec_from_file_location("module_maps_w1_idx", SCRIPT)
        mm = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mm)

        tests_all = [
            "Tests/AlphaKitTests/AlphaKitTests.swift",
            "tests/beta_mod_tests/run.py",
            "tests/test_gamma_core.py",
            "web/delta_ui.test.ts",
            "web/epsilon.spec.tsx",
        ]
        tidx = mm._build_test_index(tests_all)
        for d in ("Sources/AlphaKit", "pkg/beta_mod", "lib/gamma_core", "ui/delta_ui", "ui/epsilon"):
            self.assertEqual(
                mm._tests_for_indexed(d, [], tidx, []),
                mm.tests_for(d, [], tests_all, []),
                d,
            )
        fake_index = {
            "files": ["Sources/AlphaKit/A.swift", "pkg/beta_mod/b.py"],
            "symbols": {
                "scip-swift swift cmux . Mod/Alpha#run().": {"d": [[0, 12]], "r": [[0, 1], [0, 2]]},
                "scip-python py cmux . beta/start().": {"d": [[1, 4]], "r": []},
            },
        }
        by_dir = mm._index_decls_by_dir(fake_index)
        for d in ("Sources/AlphaKit", "pkg/beta_mod", "missing/dir"):
            self.assertEqual(by_dir.get(d, []), mm.index_decls(fake_index, d, {}))

    def test_read_text_raw_fd_crlf_symlink_and_cap(self):
        import importlib.util
        import os
        spec = importlib.util.spec_from_file_location("module_maps_w1_io", SCRIPT)
        mm = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mm)

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "crlf.txt").write_bytes(b"line1\r\nline2\r\n")
            (root / "big.txt").write_bytes(b"x" * 200)
            os.symlink(root / "crlf.txt", root / "link.txt")
            self.assertEqual(mm.read_text(root, "crlf.txt"), "line1\nline2\n")
            self.assertEqual(mm.read_text(root, "link.txt"), "")
            self.assertEqual(mm.read_text(root, "big.txt", cap=100), "")
            self.assertEqual(mm.read_text(root, "missing.txt"), "")


if __name__ == "__main__":
    unittest.main()
