#!/usr/bin/env python3
"""scripts/ci/check_test_struct_literals.py: a new test literal that names every field of another file's struct fails.

Replays the two E0063 base reds of 2026-11-27 (CapacityFallback.asked, cmux#63023) and 2026-11-28
(UpdateOptions.same_build_installed, cmux#65161): a test written before a field existed names the old fields.
"""
from __future__ import annotations

import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/check_test_struct_literals.py"
_spec = importlib.util.spec_from_file_location("check_test_struct_literals", SCRIPT)
lits = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(lits)

ENV = {**os.environ, "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.com", "GIT_COMMITTER_NAME": "t",
       "GIT_COMMITTER_EMAIL": "t@example.com", "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_SYSTEM": os.devnull}

STORE = """
/// A chat's model switch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CapacityFallback {
    pub from: String,
    pub to: String,
    pub asked: bool,
}

#[derive(Debug, Default)]
pub struct Options {
    pub a: bool,
    pub b: bool,
    pub c: Option<String>,
}

pub struct Pair { pub x: u8, pub y: u8 }
"""


def run(repo: Path, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["python3", "-I", str(SCRIPT), "--repo", str(repo), *args], capture_output=True, text=True)


class Gate(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        self.git("init", "-q", "-b", "main")
        self.write("crates/a/src/store.rs", STORE)
        self.write("crates/a/tests/old.rs", "fn t() { let _ = CapacityFallback { from: f(), to: f(), asked: false }; }\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").strip()

    def tearDown(self):
        self.tmp.cleanup()

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.repo), *args], env=ENV, capture_output=True, text=True,
                              check=True).stdout

    def write(self, path: str, text: str):
        (self.repo / path).parent.mkdir(parents=True, exist_ok=True)
        (self.repo / path).write_text(text)

    def change(self, path: str, text: str) -> subprocess.CompletedProcess:
        self.write(path, text)
        self.git("add", "-A")
        self.git("commit", "-qm", "pr")
        return run(self.repo, "check", "--base", self.base)

    def test_the_capacity_fallback_red_fails(self):
        r = self.change("crates/a/tests/new.rs", "fn t() {\n    let _ = CapacityFallback {\n        from: f(),\n"
                        "        to: f(),\n        asked: false,\n    };\n}\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("crates/a/tests/new.rs:2", r.stdout)
        self.assertIn("derive(Default)", r.stdout)

    def test_a_default_struct_with_rest_passes(self):
        r = self.change("crates/a/tests/new.rs", "fn t() { let _ = Options { a: true, ..Default::default() }; }\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_default_struct_naming_every_field_fails_with_the_rest_hint(self):
        r = self.change("crates/a/src/lib_tests.rs", "fn t() { let _ = Options { a: true, b: false, c: None }; }\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("..Default::default()", r.stdout)

    def test_a_pattern_with_rest_passes(self):
        r = self.change("crates/a/tests/new.rs", "fn t(o: Options) { let Options { a, .. } = o; }\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_the_opt_out_comment_passes(self):
        r = self.change("crates/a/tests/new.rs", "fn t() { let _ = Options { a: true, b: false, c: None }; "
                        "// struct-literal-ok: every field is the point\n}\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_literal_moved_out_of_an_inline_module_passes(self):
        # The inline-test sweep moves `mod tests { ... }` to its own `_tests.rs`, one indent shallower.
        inline = ("fn p() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n"
                  "        let _ = Options {\n            a: true,\n            b: false,\n            c: None,\n"
                  "        };\n    }\n}\n")
        self.write("crates/a/src/other.rs", inline)
        self.git("add", "-A")
        self.git("commit", "-qm", "inline")
        base = self.git("rev-parse", "HEAD").strip()
        self.write("crates/a/src/other.rs", 'fn p() {}\n#[cfg(test)]\n#[path = "other_tests.rs"]\nmod tests;\n')
        self.write("crates/a/src/other_tests.rs", "#[test]\nfn t() {\n    let _ = Options {\n        a: true,\n"
                   "        b: false,\n        c: None,\n    };\n}\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "moved")
        r = run(self.repo, "check", "--base", base)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        # A moved literal that also changes a field is written, not moved.
        self.write("crates/a/src/other_tests.rs", "#[test]\nfn t() {\n    let _ = Options {\n        a: false,\n"
                   "        b: false,\n        c: None,\n    };\n}\n")
        self.git("commit", "-qam", "edited")
        r = run(self.repo, "check", "--base", base)
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("other_tests.rs:3", r.stdout)

    def test_the_opt_out_comment_rustfmt_moves_inside_passes(self):
        # rustfmt moves `Name { // struct-literal-ok: why` to the literal's first inside line.
        r = self.change("crates/a/tests/new.rs", "fn t() {\n    let _ = Options {\n"
                        "        // struct-literal-ok: every field is the point\n"
                        "        a: true,\n        b: false,\n        c: None,\n    };\n}\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_old_literals_and_non_test_code_and_small_structs_pass(self):
        self.write("crates/a/tests/old.rs", "// touched\nfn t() { let _ = CapacityFallback { from: f(), to: f(), asked: false }; }\n")
        self.write("crates/a/src/lib.rs", "fn p() -> Options { Options { a: true, b: false, c: None } }\n")
        r = self.change("crates/a/tests/pair.rs", "fn t() { let _ = Pair { x: 1, y: 2 }; }\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_a_cfg_test_module_counts_and_the_defining_file_does_not(self):
        r = self.change("crates/a/src/other.rs", "fn p() {}\n#[cfg(test)]\nmod tests {\n    #[test]\n    fn t() {\n"
                        "        let _ = Options { a: true, b: false, c: None };\n    }\n}\n")
        self.assertEqual(r.returncode, 1, r.stdout + r.stderr)
        self.assertIn("other.rs:6", r.stdout)
        self.write("crates/a/src/store.rs", STORE + "#[cfg(test)]\nmod tests {\n    fn t() { let _ = Options { a: true, b: false, c: None }; }\n}\n")
        self.git("commit", "-qam", "own file")
        r = run(self.repo, "check", "--base", self.git("rev-parse", "HEAD~1").strip())
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)

    def test_strings_comments_and_enum_variants_are_not_literals(self):
        r = self.change("crates/a/tests/new.rs", 'fn t() {\n    let _ = "Options { a: true, b: false, c: None }";\n'
                        "    // Options { a: true, b: false, c: None }\n"
                        "    let _ = Event::Options { a: true, b: false, c: None };\n}\n")
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)


if __name__ == "__main__":
    unittest.main()
