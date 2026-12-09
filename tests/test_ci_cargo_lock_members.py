#!/usr/bin/env python3
"""scripts/ci/cargo_lock_members.py: a pull request that bumps a workspace crate without its Cargo.lock is red.

The 2026-11-29 miss: #67155 bumped cmux-rd-host (which also has its own lock) to 0.2.11, cmux-tui/Cargo.lock stayed at
0.2.10, and every cmux-tui tree build after it failed --locked (run 46266411209). workflow-start-lint runs this check
on a pull request whose diff touches a Cargo.toml or a Cargo.lock.
"""
from __future__ import annotations

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml
# tests/git_fixture_env.py, loaded by path: `python3 -I` puts no script folder on sys.path.
import importlib.util as _git_fixture_importlib  # noqa: E402
from os import path as _git_fixture_path  # noqa: E402
_git_fixture_spec = _git_fixture_importlib.spec_from_file_location(
    "git_fixture_env", _git_fixture_path.join(_git_fixture_path.dirname(_git_fixture_path.abspath(__file__)), "git_fixture_env.py"))
git_fixture_env = _git_fixture_importlib.module_from_spec(_git_fixture_spec)
_git_fixture_spec.loader.exec_module(git_fixture_env)

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts/ci"))
import cargo_lock_members as check  # noqa: E402


def lock(*packages: tuple[str, str, bool]) -> str:
    out = ["version = 4", ""]
    for name, version, registry in packages:
        out += ["[[package]]", f'name = "{name}"', f'version = "{version}"']
        if registry:
            out.append('source = "registry+https://github.com/rust-lang/crates.io-index"')
        out.append("")
    return "\n".join(out)


class CargoLockMembersTests(unittest.TestCase):
    def repo(self, files: dict[str, str]) -> Path:
        root = Path(tempfile.mkdtemp(prefix="cargo-lock-members-"))
        self.addCleanup(subprocess.run, ["rm", "-r", "--", str(root)], check=False)
        for path, text in files.items():
            (root / path).parent.mkdir(parents=True, exist_ok=True)
            (root / path).write_text(text)
        subprocess.run(["git", "init", "-q", str(root)], check=True)
        subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
        return root

    def tree(self, host_version: str, locked: str) -> Path:
        return self.repo({
            "cmux-tui/Cargo.toml": '[workspace]\nmembers = ["crates/*"]\n[workspace.package]\nversion = "1.0.0"\n',
            "cmux-tui/Cargo.lock": lock(("cmux-rd-host", locked, False), ("acpmux", "1.0.0", False),
                                        ("serde", "1.0.0", True)),
            "cmux-tui/crates/cmux-rd-host/Cargo.toml": f'[package]\nname = "cmux-rd-host"\nversion = "{host_version}"\n',
            "cmux-tui/crates/cmux-rd-host/Cargo.lock": lock(("cmux-rd-host", host_version, False)),
            "cmux-tui/crates/acpmux/Cargo.toml": '[package]\nname = "acpmux"\nversion.workspace = true\n',
            "README.md": "x\n",
        })

    def test_the_67155_bump_without_the_outer_lock_is_red(self):
        root = self.tree("0.2.11", "0.2.10")
        errors = check.check(root, ["cmux-tui/crates/cmux-rd-host/Cargo.toml"])
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("cmux-tui/Cargo.lock names cmux-rd-host 0.2.10", errors[0])
        self.assertIn("is 0.2.11", errors[0])
        self.assertEqual(check.check(root), errors)

    def test_a_lock_that_matches_is_green_and_workspace_versions_resolve(self):
        self.assertEqual(check.check(self.tree("0.2.11", "0.2.11")), [])

    def test_a_diff_outside_every_lock_tree_checks_nothing(self):
        self.assertEqual(check.check(self.tree("0.2.11", "0.2.10"), ["README.md"]), [])

    def test_a_crate_the_lock_does_not_list_is_left_to_cargo(self):
        root = self.repo({
            "w/Cargo.toml": '[workspace]\nmembers = ["a"]\n',
            "w/Cargo.lock": lock(("serde", "1.0.0", True)),
            "w/a/Cargo.toml": '[package]\nname = "a"\nversion = "0.1.0"\n',
        })
        self.assertEqual(check.check(root), [])

    def test_workflow_start_lint_runs_it_on_a_pull_request_that_touches_a_manifest_or_lock(self):
        job = yaml.safe_load((ROOT / ".github/workflows/cmux-next-guards.yml").read_text())["jobs"]["workflow-start-lint"]
        steps = job["steps"]
        checkout = next(step for step in steps if "sparse-checkout" in (step.get("with") or {}))
        patterns = checkout["with"]["sparse-checkout"].split()
        for pattern in ("Cargo.toml", "Cargo.lock", "/scripts/ci/cargo_lock_members.py"):
            self.assertIn(pattern, patterns)
        route = next(step for step in steps if step.get("id") == "touched")["run"]
        self.assertIn("cargo_lock=changed", route)
        self.assertIn(r"(^|/)Cargo\.(toml|lock)$", route)
        run = next(step for step in steps if "cargo_lock_members.py" in str(step.get("run")) and step.get("if"))
        self.assertIn("steps.touched.outputs.cargo_lock", run["if"])


if __name__ == "__main__":
    unittest.main()
