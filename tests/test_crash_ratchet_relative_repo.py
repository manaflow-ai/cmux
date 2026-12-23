#!/usr/bin/env python3
"""scripts/cmux-next/crash_ratchet.py counts the same Rust hits for `--repo .` as for the absolute path.

A test-only module declared with #[path] (`#[cfg(test)] #[path = "helpers.rs"] mod helpers;`) is test code. Its
target was normalised with os.path.normpath, which drops a leading `./`, while the scanned paths kept it, so with a
relative repo the target never matched and its unwraps counted as the crate's own: a false red.
"""

import importlib.util
import os
import shutil
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
_spec = importlib.util.spec_from_file_location(
    "crash_ratchet", os.path.join(HERE, "..", "scripts", "cmux-next", "crash_ratchet.py"))
crash_ratchet = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(crash_ratchet)

LIB = """pub fn one() -> u8 {
    1
}

#[cfg(test)]
#[path = "helpers.rs"]
mod helpers;
"""
HELPERS = """#[test]
fn reads() {
    assert_eq!(Some(super::one()).unwrap(), 1);
}
"""


class RelativeRepo(unittest.TestCase):
    def setUp(self):
        self.root = tempfile.mkdtemp(prefix="crash-ratchet-relative-")
        src = os.path.join(self.root, "cmux-tui", "crates", "demo", "src")
        os.makedirs(src)
        with open(os.path.join(src, "lib.rs"), "w") as f:
            f.write(LIB)
        with open(os.path.join(src, "helpers.rs"), "w") as f:
            f.write(HELPERS)
        self.cwd = os.getcwd()

    def tearDown(self):
        os.chdir(self.cwd)
        shutil.rmtree(self.root)

    def rust_counts(self, repo):
        scan = crash_ratchet.Scan()
        crash_ratchet.scan_rust(repo, scan, True)
        return scan.counts["rust"]

    def test_a_path_test_module_is_test_code_for_a_relative_repo(self):
        self.assertEqual(self.rust_counts(self.root), {})
        os.chdir(self.root)
        self.assertEqual(self.rust_counts("."), {})

    def test_a_plain_test_module_is_test_code_for_a_relative_repo(self):
        src = os.path.join(self.root, "cmux-tui", "crates", "demo", "src")
        with open(os.path.join(src, "lib.rs"), "w") as f:
            f.write(LIB.replace('#[path = "helpers.rs"]\n', ""))
        self.assertEqual(self.rust_counts(self.root), {})
        os.chdir(self.root)
        self.assertEqual(self.rust_counts("."), {})

    def test_a_parallel_scan_counts_what_a_serial_scan_counts(self):
        # Fast gates' critical path was this scan, one file after another (cmux-next fast gates, 2026-11-22): the
        # per-file work fans out over a fork pool, and the totals and every counted line must be the serial scan's.
        src = os.path.join(self.root, "cmux-tui", "crates", "demo", "src")
        for n in range(40):
            with open(os.path.join(src, f"m{n}.rs"), "w") as f:
                f.write("pub fn one() -> u8 {\n" + "    Some(1).unwrap();\n" * (n % 5) +
                        "    Some(2).unwrap(); // crash-allow: reviewed\n}\n")
        results = []
        for jobs in ("1", "4"):
            os.environ["CRASH_RATCHET_JOBS"] = jobs
            try:
                scan = crash_ratchet.Scan()
                crash_ratchet.scan_rust(self.root, scan, True)
            finally:
                del os.environ["CRASH_RATCHET_JOBS"]
            results.append((scan.counts, scan.waived, scan.lines))
        self.assertTrue(results[0][0]["rust"], "the fixture counts some hits")
        self.assertEqual(results[0], results[1])




class FastPathEquivalenceTests(unittest.TestCase):
    def test_collection_kinds_matches_declarations_on_edge_cases(self):
        samples = [
            "",
            "// let fake: [String: Int] = [:]\n",
            "struct Box {\n  var map: [String: Int] = [:]\n  let arr: [Int] = []\n  let x = 1\n}\n",
            "func f(\n  // comment inside signature\n  a: [String: Any],\n  _ b: inout [Int]\n) {\n  let c = Dictionary<String, Int>()\n}\n",
            "init(\n  items: Array<String>,\n  lookup: Dictionary<Int, String>\n) {\n  let d = items.reduce(into: [:]) { $0[$1] = 1 }\n}\n",
            "extension Foo {\n  func bar() {\n    if let (a, b) = pair {}\n    for item in list {}\n    lock.withLock { state in state.map[k] = 1 }\n  }\n}\n",
        ]
        for text in samples:
            lines = text.split("\n")
            d, a, o, _ = crash_ratchet.declarations(lines)
            self.assertEqual(crash_ratchet.collection_kinds(lines), (d, a, o), text)

    def test_git_grep_fast_path_matches_exported_scan_with_deleted_and_symlinked_files(self):
        import subprocess

        root = tempfile.mkdtemp(prefix="crash-ratchet-equiv-")
        try:
            subprocess.run(["git", "init", "-q", root], check=True)
            swift_src = os.path.join(root, "Packages", "macOS", "CmuxNext", "Sources", "DemoMod")
            swift_tst = os.path.join(root, "Packages", "macOS", "CmuxNext", "Tests", "DemoModTests")
            rust_src = os.path.join(root, "cmux-tui", "crates", "demo", "src")
            os.makedirs(swift_src)
            os.makedirs(swift_tst)
            os.makedirs(rust_src)
            with open(os.path.join(swift_src, "A.swift"), "w") as f:
                f.write("let x = opt!\nlet environment = 1\n/*c*/environ/*c*/ = nil\n")
            with open(os.path.join(swift_tst, "T.swift"), "w") as f:
                f.write('setenv("K", "V", 1)\n')
            with open(os.path.join(swift_tst, "Deleted.swift"), "w") as f:
                f.write('setenv("DEL", "1", 1)\n')
            target = os.path.join(root, "ext_target.swift")
            with open(target, "w") as f:
                f.write('putenv(buf)\n')
            os.symlink(target, os.path.join(swift_tst, "Sym.swift"))
            with open(os.path.join(rust_src, "lib.rs"), "w") as f:
                f.write('#[cfg(test)]\nmod helpers;\npub fn f() { Some(1).unwrap(); }\n')
            with open(os.path.join(rust_src, "helpers.rs"), "w") as f:
                f.write('pub fn h() { Some(2).unwrap(); }\n')
            subprocess.run(["git", "-C", root, "add", "Packages", "cmux-tui"], check=True)
            # Unstaged deletion of a tracked file
            os.remove(os.path.join(swift_tst, "Deleted.swift"))

            s_git = crash_ratchet.scan_tree(root, False)
            s_exp = crash_ratchet.scan_tree(root, True)
            self.assertEqual((s_git.counts, s_git.waived, s_git.banned_files, s_git.lines),
                             (s_exp.counts, s_exp.waived, s_exp.banned_files, s_exp.lines))
            env_git = crash_ratchet.scan_env_writes(root, False)
            env_exp = crash_ratchet.scan_env_writes(root, True)
            self.assertEqual(env_git, env_exp)
            self.assertTrue(s_git.counts["rust"], "rust hits must be detected")
            self.assertTrue(env_git, "env_write hits must be detected")

            # Regression test: git color.ui=always / color.grep=always must not corrupt filenames in git grep
            prev_cfg = os.environ.get("GIT_CONFIG_PARAMETERS")
            os.environ["GIT_CONFIG_PARAMETERS"] = "'color.ui=always' 'color.grep=always'"
            try:
                s_color = crash_ratchet.scan_tree(root, False)
                env_color = crash_ratchet.scan_env_writes(root, False)
            finally:
                if prev_cfg is None:
                    os.environ.pop("GIT_CONFIG_PARAMETERS", None)
                else:
                    os.environ["GIT_CONFIG_PARAMETERS"] = prev_cfg
            self.assertEqual((s_color.counts, s_color.waived, s_color.banned_files, s_color.lines),
                             (s_exp.counts, s_exp.waived, s_exp.banned_files, s_exp.lines))
            self.assertEqual(env_color, env_exp)
        finally:
            shutil.rmtree(root)


if __name__ == "__main__":
    unittest.main()
