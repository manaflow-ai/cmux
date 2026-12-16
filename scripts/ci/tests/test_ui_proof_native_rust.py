"""Native Rust implementation changes do not require a desktop UI proof."""

import sys
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ui_proof_verdict as u  # noqa: E402


class NativeRustTest(unittest.TestCase):
    def test_native_rust_is_not_visual(self) -> None:
        for path in ("Native/OptChat/optchat-chief/src/session_dir.rs", "Native/DiffSidecar/src/main.rs"):
            with self.subTest(path=path):
                self.assertEqual(u.affects([path]), "")

    def test_native_user_interface_files_remain_visual(self) -> None:
        for path in ("Native/OptChat/App.swift", "Native/OptChat/inspector/index.html"):
            with self.subTest(path=path):
                self.assertEqual(u.affects([path]), "app")


if __name__ == "__main__":
    unittest.main()
