"""Detector for RFD 0240: the iPhone Rust crates are members of cmux-tui's Cargo workspace.

A separate phone workspace (its own Cargo.lock, patches and target) was outside every PR gate that builds
cmux-tui, so a change to a shared crate broke the phone silently. This fails when a crate under
cmux-next-ios/rust/crates is not a cmux-tui member, or when a second phone lock or workspace comes back.
"""
import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PHONE = ROOT / "cmux-next-ios" / "rust"
TUI = ROOT / "cmux-tui"


class PhoneCratesInTuiWorkspace(unittest.TestCase):
    def crates(self):
        found = sorted(p.parent for p in (PHONE / "crates").glob("*/Cargo.toml"))
        self.assertTrue(found, "no phone crates found")
        return found

    def test_every_phone_crate_is_a_tui_member(self):
        members = (TUI / "Cargo.toml").read_text()
        for crate in self.crates():
            self.assertIn(f"../cmux-next-ios/rust/crates/{crate.name}", members,
                          f"{crate.name} is not in cmux-tui/Cargo.toml members (RFD 0240)")

    def test_every_phone_crate_names_the_tui_workspace(self):
        for crate in self.crates():
            text = (crate / "Cargo.toml").read_text()
            self.assertRegex(text, r'(?m)^workspace\s*=\s*"\.\./\.\./\.\./\.\./cmux-tui"',
                             f"{crate.name} must set [package] workspace = cmux-tui")

    def test_no_second_phone_workspace_or_lock(self):
        self.assertFalse((PHONE / "Cargo.lock").exists(), "the phone has no Cargo.lock of its own; cmux-tui/Cargo.lock is it")
        manifest = (PHONE / "Cargo.toml").read_text()
        self.assertIsNone(re.search(r"(?m)^\[workspace\]", manifest), "cmux-next-ios/rust must not declare a workspace")
        for crate in self.crates():
            self.assertIsNone(re.search(r"(?m)^\[workspace\]", (crate / "Cargo.toml").read_text()))

    def test_ios_release_profile_exists(self):
        self.assertRegex((TUI / "Cargo.toml").read_text(), r"(?m)^\[profile\.ios-release\]")


if __name__ == "__main__":
    unittest.main()
