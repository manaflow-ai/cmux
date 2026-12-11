#!/usr/bin/env python3
"""Every R2 cargo target key names CARGO_HOME as well as the checkout path.

Cargo's fingerprint of a third-party crate hashes the absolute path of its source file, which lies under
$CARGO_HOME/registry/src (cargo's path_args). The R2 cargo keys hashed only $GITHUB_WORKSPACE, so runners with
the same checkout path but another CARGO_HOME shared one entry: the aarch64-apple-darwin package leg restored
an entry saved with CARGO_HOME=$HOME/.cargo on a runner with another CARGO_HOME, an exact hit by key, and then
recompiled every dependency ("Compiling proc-macro2" first). With CARGO_HOME in the key such a job misses and
builds (fail closed), then saves its own entry.

A key step is a `$GITHUB_WORKSPACE | sha256sum` line followed within a few lines by a `registry=` output:
those hash CARGO_HOME too. The Zig local cache key, with no registry, keeps the checkout path alone.
"""

from __future__ import annotations

import os
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
FILES = (
    ".github/workflows/cmux-tui-build-package.yml",
    ".github/workflows/cmux-tui-spec.yml",
    ".github/workflows/cmux-next-fast-gates.yml",
    ".github/actions/cargo-build-r2/action.yml",
    "scripts/cmux-next/cloud-journey-cargo-key.sh",
)
HASH_LINE = re.compile(r'"\$GITHUB_WORKSPACE".*\|\s*sha256sum')
EXPRESSION = re.compile(r'"\$\(printf .*\| sha256sum \| cut -c1-8\)"')


def key_lines(path: str) -> list[tuple[int, str]]:
    lines = (ROOT / path).read_text(encoding="utf-8").splitlines()
    found = []
    for number, line in enumerate(lines):
        if HASH_LINE.search(line) and any("registry=" in later for later in lines[number + 1 : number + 16]):
            found.append((number + 1, line))
    return found


def run_key(line: str, workspace: str, cargo_home: str | None, home: str) -> str:
    expression = EXPRESSION.search(line)
    assert expression is not None, line
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "GITHUB_WORKSPACE": workspace, "HOME": home}
    if cargo_home is not None:
        env["CARGO_HOME"] = cargo_home
    return subprocess.run(
        ["bash", "-c", f"set -euo pipefail; printf '%s' {expression.group(0)}"],
        env=env, check=True, capture_output=True, text=True,
    ).stdout


class R2CargoKeyCargoHome(unittest.TestCase):
    def test_every_cargo_key_hashes_cargo_home(self) -> None:
        for path in FILES:
            sites = key_lines(path)
            self.assertTrue(sites, f"{path}: no R2 cargo key step found; update FILES")
            for number, line in sites:
                self.assertIn("CARGO_HOME", line, f"{path}:{number} keys the cargo target without CARGO_HOME")

    def test_another_cargo_home_is_another_key(self) -> None:
        sites = [line for path in FILES for _, line in key_lines(path)]
        for line in sites:
            ws = "/home/runner/work/cmux/cmux"
            default = run_key(line, ws, None, "/home/runner")
            self.assertRegex(default, r"^[0-9a-f]{8}$")
            self.assertEqual(default, run_key(line, ws, "/home/runner/.cargo", "/home/runner"))
            self.assertNotEqual(default, run_key(line, ws, "/opt/cargo", "/home/runner"))
            self.assertNotEqual(default, run_key(line, "/home/runner/work/cmux/other", None, "/home/runner"))

    def test_tree_leg_dependency_entry_is_not_keyed_on_the_checkout(self) -> None:
        # Elastic runners check out at /data/work/elastic/wN/..., so a checkout-keyed dependency entry hit only
        # on the slot that saved it: the darwin tree leg built 1958 crates cold (run 48373238450).
        text = (ROOT / ".github/workflows/cmux-tui-build-package.yml").read_text(encoding="utf-8")
        match = re.search(r'prefix="(cmux-tui-cargo-v\d+-\$LEG-[^"]*)"', text)
        self.assertIsNotNone(match)
        self.assertIn("$cargo_home", match.group(1))
        self.assertNotIn("$workspace", match.group(1))


if __name__ == "__main__":
    unittest.main()
