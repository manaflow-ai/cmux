#!/usr/bin/env python3
"""build-acpmux.sh seeds a commit's acpmux only from that commit's own cmux-tui tree.

A build on a fallback tree (CMUX_TUI_TREE_KEY names an older published tree) asks build-acpmux.sh for this
checkout's acpmux. The script seeded its commit-addressed cache from the fetched fallback tree anyway, so the
NEXT DEV app at bc030e71 (run 46287127857, 2026-11-29) shipped tree b4bb880a's acpmux, built at ea55962b,
which has no `acpmux machine echo` (#67510).

Each case runs the real script in a scratch repository whose pin-cmux-tui.sh names tree paths the way the
real one does (CMUX_TUI_TREE_KEY, else the checkout's own key)."""
from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/build-acpmux.sh"
OWN_KEY = "1" * 40
OLD_KEY = "2" * 40

FAKE_PIN = f"""#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${{BASH_SOURCE[0]}}")/../.." && pwd)"
[[ "${{1:-}}" == acpmux-path ]] || exit 2
key="${{CMUX_TUI_TREE_KEY:-{OWN_KEY}}}"
target="${{CMUX_TUI_TREE_TARGET:-aarch64-apple-darwin}}"
if [[ "$target" == aarch64-apple-darwin ]]; then
  echo "$root/cmux-tui/target/hosted/tree/$key/acpmux"
else
  echo "$root/cmux-tui/target/hosted/tree/$key/$target/acpmux"
fi
"""

# file(1) does not name a Mach-O slice for these stand-ins, so lipo answers for them.
FAKE_LIPO = """#!/usr/bin/env bash
[[ "$1" == -archs ]] && { echo arm64; exit 0; }
exit 1
"""


class BuildAcpmuxOwnTreeOnly(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="build-acpmux-own-tree-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.repo = self.tmp / "repo"
        (self.repo / "scripts/cmux-next").mkdir(parents=True)
        (self.repo / "cmux-tui/crates/acpmux").mkdir(parents=True)
        (self.repo / "cmux-tui/crates/acpmux/Cargo.toml").write_text("[package]\nname = \"acpmux\"\n")
        shutil.copy2(SCRIPT, self.repo / "scripts/cmux-next/build-acpmux.sh")
        pin = self.repo / "scripts/cmux-next/pin-cmux-tui.sh"
        pin.write_text(FAKE_PIN)
        pin.chmod(0o755)
        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        (bin_dir / "lipo").write_text(FAKE_LIPO)
        (bin_dir / "lipo").chmod(0o755)
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t", "-c", "commit.gpgsign=false"]
        subprocess.run([*git, "init", "-q"], check=True)
        subprocess.run([*git, "add", "-A"], check=True)
        subprocess.run([*git, "commit", "-q", "-m", "fixture"], check=True)
        self.commit = subprocess.check_output(["git", "-C", str(self.repo), "rev-parse", "HEAD"], text=True).strip()
        self.cache_bin = self.repo / f"cmux-tui/target/hosted/acpmux/in-tree-{self.commit}/arm64/acpmux"
        self.env = {
            k: v for k, v in os.environ.items()
            if not k.startswith(("CI", "GITHUB_", "CMUX_", "NX_", "CARGO_PROFILE_RELEASE_"))
        }
        self.env.update(PATH=f"{bin_dir}:{os.environ['PATH']}", CMUX_NEXT_ACPMUX_ARCHS="arm64")

    def tree_bin(self, key: str, content: str) -> Path:
        path = self.repo / f"cmux-tui/target/hosted/tree/{key}/acpmux"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(f"#!/bin/sh\necho {content}\n")
        path.chmod(0o755)
        return path

    def run_script(self, **env: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["bash", str(self.repo / "scripts/cmux-next/build-acpmux.sh"), "--cached-only"],
            env={**self.env, **env}, text=True, capture_output=True, timeout=60,
        )

    def test_own_tree_seeds_the_cache(self) -> None:
        own = self.tree_bin(OWN_KEY, "own")
        result = self.run_script()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.cache_bin.read_text(), own.read_text())
        ref = (self.cache_bin.parent / "acpmux.ref").read_text()
        self.assertIn(f"commit={self.commit}\n", ref)
        self.assertIn(f"source=same-tree {own}", ref)

    def test_own_tree_seeds_the_cache_under_a_fallback_key(self) -> None:
        own = self.tree_bin(OWN_KEY, "own")
        self.tree_bin(OLD_KEY, "old")
        result = self.run_script(CMUX_TUI_TREE_KEY=OLD_KEY)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.cache_bin.read_text(), own.read_text())

    def test_fallback_tree_never_seeds_the_cache(self) -> None:
        self.tree_bin(OLD_KEY, "old")
        result = self.run_script(CMUX_TUI_TREE_KEY=OLD_KEY)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("no cached acpmux", result.stderr)
        self.assertFalse(self.cache_bin.exists())

    def test_cache_seeded_from_another_tree_is_dropped(self) -> None:
        old = self.tree_bin(OLD_KEY, "old")
        self.cache_bin.parent.mkdir(parents=True)
        shutil.copy2(old, self.cache_bin)
        (self.cache_bin.parent / "acpmux.ref").write_text(
            f"commit={self.commit}\nsource=same-tree {old} (arm64)\narchs=arm64\nsha256=0\n")
        result = self.run_script(CMUX_TUI_TREE_KEY=OLD_KEY)
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("seeded from another commit's tree", result.stderr)
        self.assertFalse(self.cache_bin.exists())

    def test_cargo_built_cache_is_kept(self) -> None:
        self.cache_bin.parent.mkdir(parents=True)
        self.cache_bin.write_text("#!/bin/sh\necho built\n")
        self.cache_bin.chmod(0o755)
        (self.cache_bin.parent / "acpmux.ref").write_text(f"commit={self.commit}\nsource=in-tree\n")
        result = self.run_script(CMUX_TUI_TREE_KEY=OLD_KEY)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.cache_bin.read_text(), "#!/bin/sh\necho built\n")


if __name__ == "__main__":
    unittest.main()
