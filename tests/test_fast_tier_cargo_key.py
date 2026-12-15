#!/usr/bin/env python3
"""The fast-tier Cargo dependency entry changes when a declared build input changes."""

from __future__ import annotations

import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-next-steps/fast-tier-cargo-key-the-cargo-build-in-r2.sh"


class CargoKeyTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Path(self.tmp.name)
        for path in (
            "cmux-tui/Cargo.lock",
            "cmux-tui/Cargo.toml",
            "cmux-tui/rust-toolchain.toml",
            ".cargo/config.toml",
            ".github/workflows/cmux-next.yml",
            ".github/actions/setup-cmux-tui-rust/action.yml",
            ".gitmodules",
            "scripts/cmux-next/fast-tier.py",
            "scripts/cmux-next/fast-tier.json",
            "scripts/ci/fast_tier_cargo_route.py",
            "scripts/ci/cargo_target_strip.py",
            "scripts/ci/cargo-target-delta.sh",
            "scripts/blacksmith-testbox-source-mtimes.py",
            "scripts/ci/cmux-next-steps/fast-tier-cargo-run-the-fast-tier-cargo-and-script-entries.sh",
        ):
            target = self.repo / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("fixture\n", encoding="utf-8")
        target = self.repo / SCRIPT.relative_to(ROOT)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(SCRIPT, target)
        subprocess.run(["git", "init", "-q"], cwd=self.repo, check=True)
        subprocess.run(["git", "config", "user.email", "test@example.com"], cwd=self.repo, check=True)
        subprocess.run(["git", "config", "user.name", "test"], cwd=self.repo, check=True)
        subprocess.run(["git", "add", "."], cwd=self.repo, check=True)
        subprocess.run(["git", "commit", "-qm", "fixture"], cwd=self.repo, check=True)
        self.bin = self.repo / "bin"
        self.bin.mkdir()
        self._tool("rustc", "printf 'rustc 1.94.0 (fixture)\\nhost: x86_64-unknown-linux-gnu\\n'")
        self._tool("cargo", "printf 'cargo 1.94.0 (fixture)\\n'")
        self._tool("zig", "printf '0.17.0\\n'")
        self._tool("clang", "printf 'clang version 18.1.0\\n'")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _tool(self, name: str, body: str) -> None:
        path = self.bin / name
        path.write_text(f"#!/bin/sh\n{body}\n", encoding="utf-8")
        path.chmod(0o755)

    def key(self, **extra: str) -> str:
        output = self.repo / "output.txt"
        env = {
            **os.environ,
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "GITHUB_WORKSPACE": str(self.repo),
            "GITHUB_OUTPUT": str(output),
            "GITHUB_SHA": "fixture-sha",
            "RUNNER_OS": "Linux",
            "RUNNER_ARCH": "X64",
            "ImageOS": "ubuntu24",
            "ImageVersion": "fixture",
            **extra,
        }
        subprocess.run(["bash", str(SCRIPT.relative_to(ROOT))], cwd=self.repo, env=env, check=True)
        return [line.split("=", 1)[1] for line in output.read_text().splitlines() if line.startswith("target-key=")][-1]

    def test_build_flag_changes_key(self) -> None:
        self.assertNotEqual(self.key(CARGO_BUILD_JOBS="2"), self.key(CARGO_BUILD_JOBS="3"))

    def test_cache_recipe_changes_key(self) -> None:
        first = self.key()
        helper = self.repo / "scripts/ci/cmux-next-steps/fast-tier-cargo-run-the-fast-tier-cargo-and-script-entries.sh"
        helper.write_text("changed recipe\n", encoding="utf-8")
        self.assertNotEqual(first, self.key())

    def test_workspace_manifest_changes_key(self) -> None:
        first = self.key()
        manifest = self.repo / "cmux-tui/Cargo.toml"
        manifest.write_text("changed dependency features\n", encoding="utf-8")
        self.assertNotEqual(first, self.key())


if __name__ == "__main__":
    unittest.main()
