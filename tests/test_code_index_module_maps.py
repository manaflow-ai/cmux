#!/usr/bin/env python3
"""scripts/code-index/module_maps.py: one map per meaningful directory, from a small git repository."""
import gzip
import json
import sqlite3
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


def code_index(path):
    """A small index in cmux-infra tools/code_index.py's SQLite shape (the tables module_maps.py reads)."""
    db = sqlite3.connect(path)
    db.executescript("""
        CREATE TABLE files(id INTEGER PRIMARY KEY, path TEXT NOT NULL, lang TEXT);
        CREATE TABLE syms(id INTEGER PRIMARY KEY, sym TEXT NOT NULL, name TEXT NOT NULL, kind TEXT, qual TEXT,
                          lang TEXT, sig TEXT, doc TEXT);
        CREATE TABLE defs(sym INTEGER NOT NULL, file INTEGER NOT NULL, line INTEGER NOT NULL, col INTEGER,
                          start INTEGER, end INTEGER, how TEXT);
        CREATE TABLE refs(sym INTEGER NOT NULL, file INTEGER NOT NULL, line INTEGER NOT NULL, col INTEGER,
                          caller INTEGER);
    """)
    db.executemany("INSERT INTO files(id, path) VALUES (?, ?)", [
        (1, "crate/src/lib.rs"), (2, "crate/src/index.ts"), (3, "Tests/FooKitTests/FooKitTests.swift"),
        (4, "Sources/FooKit/FooView.swift")])
    db.executemany("INSERT INTO syms(id, sym, name, kind) VALUES (?, ?, ?, ?)",
                   [(1, "rust crate/start().", "start", "fn"), (2, "rust crate/App#", "App", "type")])
    db.executemany("INSERT INTO defs(sym, file, line) VALUES (?, ?, ?)", [(1, 1, 2), (2, 1, 3)])
    # App: 3 references from the tests and 1 from index.ts; start: 1 from FooView.swift, 1 from its own file.
    db.executemany("INSERT INTO refs(sym, file, line) VALUES (?, ?, ?)",
                   [(2, 3, 1), (2, 3, 2), (2, 3, 3), (2, 2, 1), (1, 4, 7), (1, 1, 3)])
    db.commit()
    db.close()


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
        index = Path(cls.tmp.name) / "index.sqlite"
        code_index(index)
        subprocess.run([sys.executable, str(SCRIPT), "generate", "--checkout", str(repo), "--sha", sha, "--repo",
                        "o/r", "--index", str(index), "--out", str(out)], check=True, capture_output=True)
        cls.indexed = json.loads(gzip.decompress(out.read_bytes()))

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

    def test_the_code_index_ranks_entry_points_by_references_and_finds_covering_tests(self):
        md = self.indexed["maps"]["crate/src"]["md"]
        self.assertLess(md.index("type App  lib.rs:3"), md.index("fn start  lib.rs:2"))  # 4 references before 1
        self.assertIn("Tests/FooKitTests/FooKitTests.swift", md.split("tests: ", 1)[1])  # only the index links them
        self.assertNotIn("FooKitTests", self.data["maps"]["crate/src"]["md"])

    def test_maps_stay_short(self):
        for d, m in self.data["maps"].items():
            self.assertLessEqual(m["md"].count("\n"), 41, d)


if __name__ == "__main__":
    unittest.main()
