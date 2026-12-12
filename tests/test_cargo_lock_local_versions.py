#!/usr/bin/env python3
"""scripts/ci/cargo_lock_local_versions.py: no Cargo.lock lags an in-repo crate's version.

#67155 bumped cmux-rd-host (excluded from the cmux-tui workspace, own Cargo.lock) to 0.2.11 and left
cmux-tui/Cargo.lock at 0.2.10, so every `--locked` cmux-tui build on feat-cmux-next failed
(cas/1 replay / Build cas-replay once). This test runs the check on the tree (it reads cmux-tui/Cargo.lock and
cmux-tui/crates/cmux-rd-host/Cargo.toml, among every other lock and manifest) and on fixtures of that shape.

Run: python3 -I tests/test_cargo_lock_local_versions.py
"""
from __future__ import annotations

import importlib.util
import tempfile
import textwrap
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CHECK = ROOT / "scripts" / "ci" / "cargo_lock_local_versions.py"
spec = importlib.util.spec_from_file_location("cargo_lock_local_versions", CHECK)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)

WORKSPACE_LOCK = "cmux-tui/Cargo.lock"
RD_HOST_MANIFEST = "cmux-tui/crates/cmux-rd-host/Cargo.toml"
REG = "registry+https://github.com/rust-lang/crates.io-index"


def write(root: Path, rel: str, text: str) -> None:
    path = root / rel
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(textwrap.dedent(text).lstrip(), encoding="utf-8")


def lock(*packages: tuple[str, str, str | None]) -> str:
    out = ["version = 4", ""]
    for name, version, source in packages:
        out += ["[[package]]", f'name = "{name}"', f'version = "{version}"']
        if source:
            out.append(f'source = "{source}"')
        out.append("")
    return "\n".join(out)


def tree(root: Path, rd_host_in_workspace_lock: str, rd_host_own_lock: str = "0.2.11") -> None:
    """The #67155 shape: a workspace with a member, an excluded path crate with its own lock, both locks listing it."""
    write(root, "ws/Cargo.toml", """
        [workspace]
        members = ["crates/app"]
        exclude = ["crates/rd-host"]

        [workspace.package]
        version = "1.4.0"
    """)
    write(root, "ws/crates/app/Cargo.toml", """
        [package]
        name = "app"
        version.workspace = true

        [dependencies]
        rd-host = { path = "../rd-host" }
    """)
    write(root, "ws/crates/rd-host/Cargo.toml", """
        [package]
        name = "rd-host"
        version = "0.2.11"
    """)
    write(root, "ws/Cargo.lock", lock(("app", "1.4.0", None), ("rd-host", rd_host_in_workspace_lock, None),
                                      ("serde", "1.0.0", REG)))
    write(root, "ws/crates/rd-host/Cargo.lock", lock(("rd-host", rd_host_own_lock, None), ("serde", "1.0.0", REG)))


class CargoLockLocalVersions(unittest.TestCase):
    def test_the_tree_has_no_stale_lock_entry(self) -> None:
        self.assertTrue((ROOT / WORKSPACE_LOCK).is_file() and (ROOT / RD_HOST_MANIFEST).is_file())
        self.assertEqual(check.stale_entries(ROOT), [])

    def test_a_bump_that_moves_only_the_crates_own_lock_fails(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree(root, rd_host_in_workspace_lock="0.2.10")
            problems = check.stale_entries(root)
            self.assertEqual(len(problems), 1, problems)
            self.assertIn("ws/Cargo.lock: rd-host 0.2.10, but its Cargo.toml says 0.2.11", problems[0])
            self.assertEqual(check.main(["x", str(root)]), 1)

    def test_both_locks_at_the_new_version_pass(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree(root, rd_host_in_workspace_lock="0.2.11")
            self.assertEqual(check.stale_entries(root), [])
            self.assertEqual(check.main(["x", str(root)]), 0)

    def test_the_crates_own_lock_lagging_fails_too(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree(root, rd_host_in_workspace_lock="0.2.11", rd_host_own_lock="0.2.10")
            problems = check.stale_entries(root)
            self.assertEqual([p.split(":")[0] for p in problems], ["ws/crates/rd-host/Cargo.lock"])

    def test_a_workspace_inherited_version_is_resolved(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree(root, rd_host_in_workspace_lock="0.2.11")
            write(root, "ws/Cargo.lock", lock(("app", "1.3.0", None), ("rd-host", "0.2.11", None)))
            problems = check.stale_entries(root)
            self.assertEqual(len(problems), 1, problems)
            self.assertIn("app 1.3.0, but its Cargo.toml says 1.4.0", problems[0])

    def test_registry_packages_and_unknown_names_are_not_checked(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            tree(root, rd_host_in_workspace_lock="0.2.11")
            write(root, "ws/Cargo.lock", lock(("app", "1.4.0", None), ("rd-host", "0.2.11", None),
                                              ("app", "0.1.0", REG), ("generated", "9.9.9", None)))
            self.assertEqual(check.stale_entries(root), [])


if __name__ == "__main__":
    unittest.main()
