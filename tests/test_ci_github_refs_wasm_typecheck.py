#!/usr/bin/env python3
"""`bun run typecheck` in webviews never fails for want of cargo.

Nightly job 149336529363 (2026-12-10): the Linux runner that only typechecks the webviews ran
`bun run typecheck`, whose step for webviews/scripts/gen-github-refs-wasm.mjs exited 1 with
`Executable not found in $PATH: "cargo"`. A type check needs the shape of src/githubRefs.wasm.ts, not
the wasm, so with no cargo the step builds nothing, keeps a store already there or writes a placeholder
module, says so, and exits 0. The runner gets no cargo.

This reads the gen-github-refs-wasm.mjs command `typecheck` runs from package.json (following
`bun run NAME`) and runs it with a PATH that has node and no cargo.

Run: python3 tests/test_ci_github_refs_wasm_typecheck.py
"""
from __future__ import annotations

import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
GEN = "scripts/gen-github-refs-wasm.mjs"
CRATE = "cmux-tui/crates/cmux-github-refs"


def typecheck_wasm_args() -> list[str]:
    """The arguments `bun run typecheck` passes gen-github-refs-wasm.mjs (following bun run NAME)."""
    scripts = json.loads((ROOT / "webviews/package.json").read_text())["scripts"]
    seen: set[str] = set()

    def walk(name: str) -> list[str] | None:
        if name in seen or name not in scripts:
            return None
        seen.add(name)
        for part in scripts[name].split("&&"):
            words = shlex.split(part)
            if GEN in words:
                return words[words.index(GEN) + 1:]
            if words[:2] == ["bun", "run"] and len(words) > 2:
                found = walk(words[2])
                if found is not None:
                    return found
        return None

    found = walk("typecheck")
    if found is None:
        raise AssertionError(f"`bun run typecheck` does not run {GEN}: this test reads nothing")
    return found


def tracked(prefix: str) -> list[str]:
    out = subprocess.run(["git", "ls-files", "-z", "--", prefix], cwd=ROOT, capture_output=True, text=True,
                         check=True).stdout
    return [p for p in out.split("\0") if p]


class TypecheckWithoutCargo(unittest.TestCase):
    def setUp(self):
        node = shutil.which("node")
        if node is None:
            self.skipTest("no node")
        self.tmp = Path(tempfile.mkdtemp(prefix="github-refs-typecheck-"))
        self.tree = self.tmp / "tree"
        files = [f"webviews/{GEN}", "cmux-tui/rust-toolchain.toml", *tracked(f"{CRATE}/Cargo.toml"),
                 *tracked(f"{CRATE}/src")]
        for rel in files:
            dest = self.tree / rel
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(ROOT / rel, dest)
        (self.tree / "webviews/src").mkdir(parents=True, exist_ok=True)
        self.bin = self.tmp / "bin"  # node only: no cargo, rustup or rustc
        self.bin.mkdir()
        (self.bin / "node").symlink_to(os.path.realpath(node))
        self.env = {**os.environ, "PATH": str(self.bin), "CARGO_TARGET_DIR": str(self.tmp / "target")}
        for name in ("RUSTUP_HOME", "CARGO_HOME"):
            self.env.pop(name, None)
        self.out = self.tree / "webviews/src/githubRefs.wasm.ts"

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def run_typecheck_step(self) -> subprocess.CompletedProcess:
        return subprocess.run([str(self.bin / "node"), str(self.tree / "webviews" / GEN), *typecheck_wasm_args()],
                              cwd=self.tree / "webviews", env=self.env, capture_output=True, text=True, timeout=120)

    def test_no_cargo_writes_a_module_for_the_type_check(self):
        done = self.run_typecheck_step()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("cargo", done.stderr, "the step says why it built no wasm")
        text = self.out.read_text()
        self.assertIn("export const GITHUB_REFS_WASM", text)
        self.assertEqual(text.split("\n")[1], "// source none", "a placeholder must never pass for a built store")

    def test_no_cargo_keeps_a_store_already_there(self):
        store = '// Generated\n// source 0123456789abcdef\nexport const GITHUB_REFS_WASM =\n  "AGFzbQ==";\n'
        self.out.write_text(store)
        done = self.run_typecheck_step()
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(self.out.read_text(), store)


if __name__ == "__main__":
    unittest.main()
