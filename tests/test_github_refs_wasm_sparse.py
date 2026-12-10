#!/usr/bin/env python3
"""The GitHub reference wasm builds from its own crate, in any checkout that runs the web bundle build.

webviews/scripts/gen-github-refs-wasm.mjs (webviews' postinstall, build-web-bundles.sh) builds cmux-tui crate
cmux-github-refs to wasm. Run 48526127320 (2026-12-10): the push path of cmux-next-web-bundle-publish.yml checks out
a sparse tree with no cmux-tui/, and every new web key failed in `bun install` with
`ENOENT: no such file or directory, scandir 'cmux-tui/crates/cmux-github-refs/src'`, even under --best-effort.

This pins three things:
- --best-effort (postinstall) warns and exits 0 when the crate is not in the checkout.
- The build needs only the crate and cmux-tui/rust-toolchain.toml, not the whole cargo workspace (which loads every
  member and path dependency, about 250 MB of a sparse job's blobs): checked by a real build when cargo has the
  wasm32 target (CMUX_GITHUB_REFS_WASM_BUILD=1 makes a missing toolchain a failure instead of a skip).
- Every job that runs scripts/cmux-next/build-web-bundles.sh from a static sparse list checks out those files, as git
  decides from the list verbatim. There is no allowlist.

Run: python3 -I tests/test_github_refs_wasm_sparse.py
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import unittest

import yaml

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "webviews/scripts/gen-github-refs-wasm.mjs"
CRATE = "cmux-tui/crates/cmux-github-refs"
TOOLCHAIN = "cmux-tui/rust-toolchain.toml"
RUNS_BUILD = re.compile(r"scripts/cmux-next/build-web-bundles\.sh\b")


def tracked(prefix: str) -> list[str]:
    out = subprocess.run(["git", "ls-files", "-z", "--", prefix], cwd=ROOT, capture_output=True, text=True,
                         check=True).stdout
    return sorted(p for p in out.split("\0") if p)


def needed() -> list[str]:
    return [TOOLCHAIN] + tracked(f"{CRATE}/Cargo.toml") + tracked(f"{CRATE}/src")


def scratch(files: list[str]) -> Path:
    """A throwaway tree with the generator and FILES copied from this checkout."""
    tmp = Path(tempfile.mkdtemp(prefix="github-refs-wasm-"))
    for rel in ["webviews/scripts/gen-github-refs-wasm.mjs", *files]:
        dest = tmp / rel
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(ROOT / rel, dest)
    (tmp / "webviews/src").mkdir(parents=True, exist_ok=True)
    return tmp


def run_generator(tree: Path, *args: str, env: dict | None = None) -> subprocess.CompletedProcess:
    node = shutil.which("node") or shutil.which("bun")
    if node is None:
        raise unittest.SkipTest("no node or bun")
    return subprocess.run([node, str(tree / "webviews/scripts/gen-github-refs-wasm.mjs"), *args], cwd=tree,
                          capture_output=True, text=True, timeout=600, env=env or os.environ.copy())


def sparse_jobs() -> list[tuple[str, str, list[str], bool]]:
    found = []
    for doc in sorted(ROOT.glob(".github/workflows/*.yml")) + sorted(ROOT.glob(".github/actions/*/action.yml")):
        data = yaml.safe_load(doc.read_text()) or {}
        jobs = dict(data.get("jobs") or {})
        if isinstance(data.get("runs"), dict):
            jobs["(composite)"] = data["runs"]
        for name, job in jobs.items():
            steps = [s for s in (job or {}).get("steps") or [] if isinstance(s, dict)]
            if not any(RUNS_BUILD.search(str(s.get("run") or "")) for s in steps):
                continue
            for step in steps:
                if not str(step.get("uses") or "").startswith("actions/checkout@"):
                    continue
                w = step.get("with") or {}
                sparse = w.get("sparse-checkout")
                if not sparse or "${{" in str(sparse):
                    continue
                patterns = [line.strip() for line in str(sparse).splitlines()
                            if line.strip() and not line.strip().startswith("#")]
                cone = str(w.get("sparse-checkout-cone-mode", True)).lower() != "false"
                found.append((str(doc.relative_to(ROOT)), name, patterns, cone))
    return found


def left_out(patterns: list[str], cone: bool, files: list[str]) -> list[str]:
    with tempfile.TemporaryDirectory(prefix="sparse-refs-") as tmp:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        env.pop("BASH_ENV", None)

        def git(*args: str, **kw) -> str:
            return subprocess.run(["git", *args], cwd=tmp, env=env, capture_output=True, text=True, check=True,
                                  **kw).stdout

        git("init", "-q")
        for f in files:
            p = Path(tmp) / f
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text("x\n")
        git("add", "-A")
        git("-c", "user.name=t", "-c", "user.email=t@t", "commit", "-qm", "fixture")
        git("sparse-checkout", "set", "--cone" if cone else "--no-cone", "--stdin", input="\n".join(patterns) + "\n")
        return sorted(line[2:] for line in git("ls-files", "-t").splitlines() if line.startswith("S "))


class GithubRefsWasmSparseTest(unittest.TestCase):
    def test_best_effort_without_the_crate_exits_zero(self):
        tree = scratch([])
        try:
            done = run_generator(tree, "--best-effort")
        finally:
            shutil.rmtree(tree, ignore_errors=True)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertIn("--best-effort", done.stderr)

    def test_strict_without_the_crate_fails_with_a_reason(self):
        tree = scratch([])
        try:
            done = run_generator(tree)
        finally:
            shutil.rmtree(tree, ignore_errors=True)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn("cmux-github-refs", done.stderr)
        self.assertNotIn("    at ", done.stderr, "a missing crate is a reason, not a stack trace")

    def test_builds_from_the_crate_alone(self):
        strict = os.environ.get("CMUX_GITHUB_REFS_WASM_BUILD") == "1"
        cargo = shutil.which("cargo")
        if cargo is None and not strict:
            self.skipTest("no cargo")
        tree = scratch(needed())
        try:
            env = {**os.environ, "CARGO_TARGET_DIR": str(tree / "target")}
            done = run_generator(tree, env=env)
            if done.returncode != 0 and not strict and "wasm32" in done.stderr:
                self.skipTest("no wasm32-unknown-unknown target")
            self.assertEqual(done.returncode, 0, done.stdout + done.stderr)
            out = (tree / "webviews/src/githubRefs.wasm.ts").read_text()
            self.assertIn("export const GITHUB_REFS_WASM", out)
        finally:
            shutil.rmtree(tree, ignore_errors=True)

    def test_every_web_bundle_build_checkout_carries_the_crate(self):
        files = needed()
        jobs = sparse_jobs()
        self.assertTrue(jobs, "no job runs build-web-bundles.sh from a sparse checkout: the scan reads nothing")
        misses = []
        for doc, job, patterns, cone in jobs:
            missing = left_out(patterns, cone, files)
            if missing:
                misses.append(f"{doc} job {job}: its sparse-checkout leaves out {', '.join(missing)}")
        self.assertEqual(misses, [], f"build-web-bundles.sh builds {CRATE} to wasm; add {CRATE}/ and {TOOLCHAIN}:\n"
                         + "\n".join(misses))


if __name__ == "__main__":
    unittest.main()
