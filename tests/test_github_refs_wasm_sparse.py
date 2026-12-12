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
- When `rustup target add` fails (Nightly job 149127232336, 2026-12-10: the shared 1.95 toolchain took
  "Cross-device link (os error 18)", then cargo failed E0463), the build installs the channel with the target into a
  private RUSTUP_HOME (CMUX_WASM_RUSTUP_HOME) and builds with that, reusing it next time; when that fails as well it
  fails with rustup's reason and never runs cargo into E0463.
- Every job that runs scripts/cmux-next/build-web-bundles.sh from a static sparse list checks out those files, as git
  decides from the list verbatim. There is no allowlist.
- So does every webviews/ checkout of a job that runs `gallery:build`: the gallery imports githubRefsStore.ts, which
  imports the generated module (gallery advisory capture, run 48975671622, 2026-12-12: every PR's capture failed
  "Cannot find module './githubRefs.wasm'" because its sparse checkout left the crate out).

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
RUNS_GALLERY = re.compile(r"\bgallery:build\b")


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
    # These tests are about the build, so the generator neither fetches the published module nor reads the
    # shared cache: either would skip the build and pass them with no cargo run (fleet run on cmux#79487,
    # 2026-12-11, after the base gained the cache and the fetch).
    env = {**(env or os.environ), "CMUX_GITHUB_REFS_WASM_FETCH": "0",
           "CMUX_GITHUB_REFS_WASM_CACHE": str(tree / "wasm-cache")}
    return subprocess.run([node, str(tree / "webviews/scripts/gen-github-refs-wasm.mjs"), *args], cwd=tree,
                          capture_output=True, text=True, timeout=600, env=env)


def sparse_jobs() -> list[tuple[str, str, list[str], bool]]:
    found = []
    for doc in sorted(ROOT.glob(".github/workflows/*.yml")) + sorted(ROOT.glob(".github/actions/*/action.yml")):
        data = yaml.safe_load(doc.read_text()) or {}
        jobs = dict(data.get("jobs") or {})
        if isinstance(data.get("runs"), dict):
            jobs["(composite)"] = data["runs"]
        for name, job in jobs.items():
            steps = [s for s in (job or {}).get("steps") or [] if isinstance(s, dict)]
            builds = any(RUNS_BUILD.search(str(s.get("run") or "")) for s in steps)
            gallery = any(RUNS_GALLERY.search(str(s.get("run") or "")) for s in steps)
            if not (builds or gallery):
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
                # A job's side checkouts (a gallery job's base-branch status scripts, cmux-scheme-compile's
                # .ci-pool-mint token scripts under its own `path:`) build no page: only a checkout of webviews/,
                # or a bundle build's workspace-root checkout, needs the crate.
                web = any(p.strip("/") == "webviews" for p in patterns)
                side = str(w.get("path") or "").strip("./") != ""
                if not web and (side or not builds):
                    continue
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


FAKE_RUSTUP = r"""#!/bin/sh
echo "rustup RUSTUP_HOME=${RUSTUP_HOME:-} $*" >> "$FAKE_LOG"
has() { ls -d "${RUSTUP_HOME:-/nonexistent}"/toolchains/*/lib/rustlib/wasm32-unknown-unknown/lib >/dev/null 2>&1; }
case "$1 $2" in
  "target list") has && echo wasm32-unknown-unknown; echo aarch64-apple-darwin; exit 0 ;;
  "target add") echo "error: could not rename 'component' file: Cross-device link (os error 18)" >&2; exit 1 ;;
  "toolchain install")
    [ "$FAKE_INSTALL" = fail ] && { echo "error: could not download the toolchain" >&2; exit 1; }
    mkdir -p "$RUSTUP_HOME/toolchains/$3-fake/lib/rustlib/wasm32-unknown-unknown/lib"; exit 0 ;;
esac
exit 0
"""

FAKE_RUSTC = r"""#!/bin/sh
echo "rustc RUSTUP_HOME=${RUSTUP_HOME:-} $*" >> "$FAKE_LOG"
for t in "${RUSTUP_HOME:-/nonexistent}"/toolchains/*-fake; do [ -d "$t" ] && { echo "$t"; exit 0; }; done
echo /nonexistent
"""

FAKE_CARGO = r"""#!/bin/sh
echo "cargo RUSTUP_HOME=${RUSTUP_HOME:-} $*" >> "$FAKE_LOG"
ls -d "${RUSTUP_HOME:-/nonexistent}"/toolchains/*/lib/rustlib/wasm32-unknown-unknown/lib >/dev/null 2>&1 || {
  echo "error[E0463]: can't find crate for \`std\`" >&2; exit 101; }
mkdir -p "$CARGO_TARGET_DIR/wasm32-unknown-unknown/release"
printf 'wasm' > "$CARGO_TARGET_DIR/wasm32-unknown-unknown/release/cmux_github_refs.wasm"
"""


class RustupTargetAddFails(unittest.TestCase):
    """A host whose shared toolchain cannot take the wasm target (Nightly job 149127232336)."""

    def setUp(self):
        self.tree = scratch(needed())
        self.bin = self.tree / "fakebin"
        self.bin.mkdir()
        for name, body in (("rustup", FAKE_RUSTUP), ("rustc", FAKE_RUSTC), ("cargo", FAKE_CARGO)):
            (self.bin / name).write_text(body)
            (self.bin / name).chmod(0o755)
        self.log = self.tree / "calls.log"
        self.log.touch()
        self.env = {**os.environ, "PATH": f"{self.bin}:{os.environ.get('PATH', '')}", "FAKE_LOG": str(self.log),
                    "CARGO_TARGET_DIR": str(self.tree / "target"),
                    "CMUX_WASM_RUSTUP_HOME": str(self.tree / "rustup-wasm")}
        self.env.pop("RUSTUP_HOME", None)

    def tearDown(self):
        shutil.rmtree(self.tree, ignore_errors=True)

    def calls(self, tool: str) -> list[str]:
        return [line for line in self.log.read_text().splitlines() if line.startswith(f"{tool} ")]

    def test_builds_with_a_rustup_home_of_its_own(self):
        done = run_generator(self.tree, env=self.env)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr + self.log.read_text())
        own = self.tree / "rustup-wasm"
        builds = self.calls("cargo")
        self.assertEqual(len(builds), 1, self.log.read_text())
        self.assertIn(f"RUSTUP_HOME={own} ", builds[0], "cargo must build with the home that has the target")
        installs = [c for c in self.calls("rustup") if " toolchain install " in c]
        self.assertEqual(len(installs), 1, self.log.read_text())
        self.assertIn("wasm32-unknown-unknown", installs[0])
        self.assertIn("GITHUB_REFS_WASM", (self.tree / "webviews/src/githubRefs.wasm.ts").read_text())

        # The next build reuses that home: no second install.
        (self.tree / "webviews/src/githubRefs.wasm.ts").unlink()
        shutil.rmtree(self.tree / "wasm-cache", ignore_errors=True)
        self.log.write_text("")
        done = run_generator(self.tree, env=self.env)
        self.assertEqual(done.returncode, 0, done.stdout + done.stderr + self.log.read_text())
        self.assertFalse([c for c in self.calls("rustup") if " toolchain install " in c], self.log.read_text())
        self.assertEqual(len(self.calls("cargo")), 1, self.log.read_text())

    def test_fails_loudly_and_never_runs_cargo_into_e0463(self):
        done = run_generator(self.tree, env={**self.env, "FAKE_INSTALL": "fail"})
        self.assertNotEqual(done.returncode, 0, done.stdout + done.stderr)
        self.assertEqual(self.calls("cargo"), [], "cargo ran without the target: E0463 hides the real reason")
        self.assertIn("Cross-device link", done.stderr)
        self.assertIn("could not download the toolchain", done.stderr)
        self.assertNotIn("E0463", done.stderr)


if __name__ == "__main__":
    unittest.main()
