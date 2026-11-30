#!/usr/bin/env python3
"""The microVM host daemon (cmux-vmd) and its placement, abuse-limit and pause/resume internals stay private.

Leo, 2026-11-29: "and then all interactive things you need to be able to use our protocol (btw this along side our
cmux-vmd internals of pause-resume and our algorithms absolutely must be private.) so that autocloud can work.
autoscaling, etc."

The daemon lives in manaflow-ai/cmux-platform (crates/cmux-vmd), with its host scripts and publish workflows. Public
cmux keeps only the protocol interactive clients speak (cmux-tui-machine-protocol, the agent protocol). This fails if
the crate, its scripts or its workflows come back here; put the change in cmux-platform instead.
"""
import tomllib
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HOME = "manaflow-ai/cmux-platform crates/cmux-vmd"
PATHS = (
    "cmux-tui/crates/cmux-vmd",
    "scripts/cmux-vmd",
    ".github/workflows/cmux-vmd-host-artifacts.yml",
    ".github/workflows/vmd-snapshot-store.yml",
    ".github/workflows/vmd-workvm-drill.yml",
    "scripts/ci/vmd-snapshot-store-bucket.py",
)


class VmdStaysPrivate(unittest.TestCase):
    def test_no_vmd_paths(self):
        back = [p for p in PATHS if (ROOT / p).exists()]
        self.assertEqual(back, [], f"cmux-vmd internals are private: move {back} to {HOME}")

    def test_no_crate_named_cmux_vmd(self):
        named = []
        for manifest in (ROOT / "cmux-tui").glob("crates/*/Cargo.toml"):
            pkg = tomllib.loads(manifest.read_text()).get("package", {})
            if str(pkg.get("name", "")).startswith("cmux-vmd"):
                named.append(str(manifest.relative_to(ROOT)))
        self.assertEqual(named, [], f"cmux-vmd internals are private: move {named} to {HOME}")

    def test_workspace_has_no_vmd_member(self):
        ws = tomllib.loads((ROOT / "cmux-tui/Cargo.toml").read_text()).get("workspace", {})
        members = [m for m in ws.get("members", []) if "cmux-vmd" in m]
        self.assertEqual(members, [], f"cmux-vmd internals are private: drop {members}; the crate lives in {HOME}")


if __name__ == "__main__":
    unittest.main()
