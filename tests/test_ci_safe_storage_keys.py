#!/usr/bin/env python3
"""scripts/ci/safe_storage_keys.py refuses every nightly that could drop saved cookies or passwords, and only those.

Each case commits the three files the check reads (scripts/cmux-next/safe-storage-keys.json,
scripts/cmux-next/cef-manifest.json, Resources/Info.plist) to a throwaway git repo as a live nightly and a candidate,
then runs the check as the nightly's decide step does (decide-safe-storage-keys.sh). The repo's own key list and the
nightly that is live as this test was written are covered too. Run: python3 tests/test_ci_safe_storage_keys.py
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/safe_storage_keys.py"
KEYS = ROOT / "scripts/cmux-next/safe-storage-keys.json"

V10 = {"tag": "v10", "salt": "saltysalt"}
V11 = {"tag": "v11", "salt": "pepper"}
V12 = {"tag": "v12", "salt": "chili"}
PLIST_SET = "$(PRODUCT_BUNDLE_IDENTIFIER)/Chromium"


def plist(product_dir_name: str | None) -> str:
    entry = f"<key>CrProductDirName</key><string>{product_dir_name}</string>" if product_dir_name else ""
    return ('<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" '
            '"http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict>'
            f"<key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>{entry}</dict></plist>")


class Repo:
    def __init__(self, path: Path) -> None:
        self.path = path
        self.git("init", "-q")
        self.git("config", "user.email", "test@example.invalid")
        self.git("config", "user.name", "test")

    def git(self, *args: str) -> str:
        return subprocess.run(["git", "-C", str(self.path), *args], check=True, capture_output=True,
                              text=True).stdout.strip()

    def build(self, chromium: str = "159.0.8154.59", product_dir_name: str | None = PLIST_SET,
              keys: list[dict] | None = None, shipped: str = "v10", verified: int | None = None) -> str:
        """Commits one build's files; keys=None is a build from before the key list."""
        files = {
            "scripts/cmux-next/cef-manifest.json": json.dumps({"chromium": chromium}),
            "Resources/Info.plist": plist(product_dir_name),
        }
        key_file = self.path / "scripts/cmux-next/safe-storage-keys.json"
        if keys is not None:
            major = int(chromium.split(".")[0]) if verified is None else verified
            files["scripts/cmux-next/safe-storage-keys.json"] = json.dumps(
                {"verified_chromium_major": major, "keys": keys, "shipped_key": shipped})
        elif key_file.exists():
            key_file.unlink()
        for name, text in files.items():
            target = self.path / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text, encoding="utf-8")
        self.git("add", "-A")
        self.git("commit", "-q", "--allow-empty", "-m", "build")
        return self.git("rev-parse", "HEAD")

    def check(self, head: str, live: str) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, "-I", str(SCRIPT), "check", "--head", head, "--live", live,
                               "--repo", str(self.path)], capture_output=True, text=True)


class SafeStorageKeyCheckTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.repo = Repo(Path(self.tmp.name))

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def assertKept(self, head: str, live: str) -> None:
        result = self.repo.check(head, live)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertIn("Kept:", result.stdout)

    def assertRefused(self, head: str, live: str, *reasons: str) -> None:
        result = self.repo.check(head, live)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("::error title=This nightly could drop saved cookies or passwords::", result.stdout)
        for reason in reasons:
            self.assertIn(reason, result.stdout)

    def test_the_first_guarded_nightly_after_todays_live_one_is_kept(self) -> None:
        # Live today: Chromium 159 with CrProductDirName set, no key list, so it reads and writes v10 only.
        live = self.repo.build(keys=None)
        head = self.repo.build(keys=[V10, V11])
        self.assertKept(head, live)

    def test_a_nightly_that_keeps_the_same_keys_is_kept(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10, V11])
        self.assertKept(head, live)

    def test_going_back_to_a_cef_159_build_without_crproductdirname_is_refused(self) -> None:
        # #75865's builds used v11 and could not read v10: an update from one of them is kept (the guarded build
        # knows v11), but this build's v10 data would be lost going back to it.
        live = self.repo.build(product_dir_name=None, keys=None)
        head = self.repo.build(keys=[V10, V11])
        self.assertRefused(head, live, "rollback:", "uses v10")

    def test_a_new_key_its_chromium_uses_at_once_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(chromium="160.0.1.0", keys=[V10, V11, V12], shipped="v12")
        self.assertRefused(head, live, "rollback:", "uses v12", "first")

    def test_a_new_key_shipped_in_two_nightlies_is_kept(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        learns = self.repo.build(keys=[V10, V11, V12])  # knows v12, its Chromium still uses v10
        self.assertKept(learns, live)
        uses = self.repo.build(chromium="160.0.1.0", keys=[V10, V11, V12], shipped="v12")
        self.assertKept(uses, learns)

    def test_dropping_a_key_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10])
        self.assertRefused(head, live, "update:", "under v11", "does not know that key")

    def test_changing_a_salt_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=[V10, {"tag": "v11", "salt": "paprika"}])
        self.assertRefused(head, live, "update:", "under v11", "'paprika'")

    def test_a_chromium_roll_nobody_checked_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(chromium="160.0.1.0", keys=[V10, V11], verified=159)
        self.assertRefused(head, live, "ships Chromium 160.0.1.0", "verified_chromium_major")

    def test_losing_crproductdirname_moves_to_a_key_the_live_nightly_knows(self) -> None:
        # Chromium then uses v11; the guarded build moves everything to v11 and the live one moves it back.
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(product_dir_name=None, keys=[V10, V11])
        self.assertKept(head, live)

    def test_a_build_without_a_key_list_is_refused(self) -> None:
        live = self.repo.build(keys=[V10, V11])
        head = self.repo.build(keys=None)
        self.assertRefused(head, live, "has no scripts/cmux-next/safe-storage-keys.json")

    def test_a_commit_it_cannot_read_fails_closed(self) -> None:
        head = self.repo.build(keys=[V10, V11])
        result = self.repo.check(head, "0" * 40)
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)

    def test_this_repo_s_key_list_is_kept_against_itself(self) -> None:
        listed = json.loads(KEYS.read_text(encoding="utf-8"))
        self.assertIn(listed["shipped_key"], {key["tag"] for key in listed["keys"]})
        live = self.repo.build(keys=None)
        head = self.repo.build(keys=listed["keys"], shipped=listed["shipped_key"],
                               verified=listed["verified_chromium_major"],
                               chromium=f"{listed['verified_chromium_major']}.0.0.0")
        self.assertKept(head, live)


if __name__ == "__main__":
    unittest.main()
