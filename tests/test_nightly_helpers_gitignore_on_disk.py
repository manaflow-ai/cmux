"""The nightly rust helpers job checks out every .gitignore, so Cargo never reads one from the object store.

The helpers job (.github/workflows/nightly-pr-build.yml) checks out a sparse set with `filter: blob:none`.
A .gitignore outside that set (the root one) sits in the index as skip-worktree. Cargo (gix) walks a
package to fingerprint a build script; for a skip-worktree .gitignore it reads the blob from the object
store, and a blobless checkout may not have it. Cargo then stops: "failed to determine package
fingerprint for build script ... Failed to update the excludes stack to see if a path is excluded".

setup-cmux-tui-rust fetches those blobs first (sparse-gitignore-blobs.sh), and the job still failed this
way on fresh runners after that step reported "all 45 skipped .gitignore blobs present" (runs 49064764860,
49065874947 and 49069400446, 2026-12-13). Checking every .gitignore out leaves no skip-worktree .gitignore:
gix reads each from disk and never asks the object store.
"""

from __future__ import annotations

import os
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
WORKFLOW = ROOT / ".github/workflows/nightly-pr-build.yml"


def helper_sparse_patterns() -> list[str]:
    text = WORKFLOW.read_text()
    helpers = text.split("\n  helpers:\n", 1)[1]
    checkout = helpers.split("\n      - name: Use the merge ref's Nightly driver", 1)[0]
    block = checkout.split("sparse-checkout: |\n", 1)[1]
    patterns = []
    for line in block.splitlines():
        if not line.startswith("            "):
            break
        stripped = line.strip()
        if stripped and not stripped.startswith("#"):
            patterns.append(stripped)
    return patterns


def cargo_runs() -> bool:
    # A rustup shim with no default toolchain is on PATH on some machines: it is not a cargo that can walk.
    if not shutil.which("cargo"):
        return False
    probe = subprocess.run(["cargo", "--version"], capture_output=True, text=True, cwd=tempfile.gettempdir())
    return probe.returncode == 0


def git(*args: str, cwd: Path) -> str:
    env = {**os.environ, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
           "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t", "GIT_COMMITTER_NAME": "t",
           "GIT_COMMITTER_EMAIL": "t@t", "GIT_TERMINAL_PROMPT": "0"}
    return subprocess.run(["git", *args], cwd=cwd, env=env, check=True, capture_output=True, text=True).stdout


class HelpersCheckoutHasEveryGitignoreOnDisk(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        src = self.tmp / "src"
        (src / "crate/src").mkdir(parents=True)
        (src / "other").mkdir()
        (src / ".gitignore").write_text("/target\ntarget/\n")
        (src / "other/.gitignore").write_text("*.tmp\n")
        (src / "other/file.txt").write_text("x\n")
        (src / "crate/Cargo.toml").write_text(
            '[package]\nname = "walkme"\nversion = "0.1.0"\nedition = "2021"\npublish = false\n')
        # No rerun-if-changed: Cargo fingerprints this build script by walking the whole package.
        (src / "crate/build.rs").write_text("fn main() {}\n")
        (src / "crate/src/main.rs").write_text("fn main() {}\n")
        git("init", "-q", "-b", "main", ".", cwd=src)
        git("add", "-A", cwd=src)
        git("commit", "-qm", "c", cwd=src)
        git("config", "uploadpack.allowFilter", "true", cwd=src)
        git("config", "uploadpack.allowAnySHA1InWant", "true", cwd=src)
        self.work = self.tmp / "work"
        git("clone", "-q", "--no-checkout", "--filter=blob:none", f"file://{src}", str(self.work), cwd=self.tmp)
        git("config", "core.sparseCheckout", "true", cwd=self.work)
        # The helpers job's patterns that name no path of their own, plus the package as a path.
        extra = [p for p in helper_sparse_patterns() if not p.startswith("/")]
        (self.work / ".git/info/sparse-checkout").write_text("\n".join(["/crate/", *extra]) + "\n")
        git("checkout", "-q", "main", cwd=self.work)
        # A fresh runner has no way to fetch a blob later on: Cargo only sees what is already here.
        git("remote", "set-url", "origin", f"file://{self.tmp}/gone", cwd=self.work)

    def test_no_gitignore_is_left_skip_worktree(self) -> None:
        skipped = [line for line in git("ls-files", "-t", cwd=self.work).splitlines()
                   if line.startswith("S ") and Path(line[2:]).name == ".gitignore"]
        self.assertEqual(skipped, [], "the helpers job's sparse-checkout must check out every .gitignore")
        self.assertTrue((self.work / ".gitignore").is_file())
        self.assertFalse((self.work / "other/file.txt").exists(), "only .gitignore files join the sparse set")

    @unittest.skipUnless(cargo_runs(), "no cargo that runs (missing, or a rustup shim with no toolchain)")
    def test_cargo_walks_the_package_in_the_blobless_sparse_checkout(self) -> None:
        crate = self.work / "crate"
        (crate / "target").mkdir()
        env = {**os.environ, "CARGO_TARGET_DIR": str(crate / "target"), "CARGO_NET_OFFLINE": "true"}
        out = subprocess.run(["cargo", "package", "--list", "--allow-dirty", "--offline"], cwd=crate, env=env,
                             capture_output=True, text=True)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("build.rs", out.stdout)


if __name__ == "__main__":
    unittest.main()
