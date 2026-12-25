#!/usr/bin/env python3
"""Exercise the actual pin-cmux-tui.sh fetch-acpmux and acpmux-path verbs.

Only the publication wait, dirty-check policy and transport are replaced by
local fixtures. The real target selection, paths, manifest validation, hash
checks and install code run on every case, without a network or daemon.
"""
from __future__ import annotations

import hashlib
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/cmux-next/pin-cmux-tui.sh"
KEY = "a" * 40
COMPAT = "b" * 40
OWNER = "c" * 40
WIN = "x86_64-pc-windows-gnu"
MAC = "aarch64-apple-darwin"
LINUX = ("x86_64-unknown-linux-musl", "aarch64-unknown-linux-musl")
DAEMON = hashlib.sha256(b"daemon").hexdigest()
PAYLOAD = b"fixture-acpmux\n"
DIGEST = hashlib.sha256(PAYLOAD).hexdigest()

# Insert just before the real command dispatch. No network access.
STUBS = """
refuse_dirty_source() { :; }
refuse_unpushed_source() { :; }
require_target_in_tree() { :; }
wait_for_tree() {
  published_key="$FIXTURE_PUBLISHED_KEY"
  published="$FIXTURE_DAEMON_SHA"
}
download() {
  local relative
  [[ "$1" == "$BASE/"* ]] || return 1
  relative="${1#"$BASE/"}"
  printf '%s\\n' "$relative" >> "$FIXTURE_DOWNLOAD_LOG"
  cp "$FIXTURE_PUBLICATION/$relative" "$2"
}
"""


class PortableAcpmuxFetch(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.publication = self.root / "publication"
        self.store = self.root / "store"
        self.log = self.root / "requests"
        self.script = self.root / "pin-cmux-tui.sh"
        source = SCRIPT.read_text(encoding="utf-8")
        dispatch = 'cmd="${1:-}"'
        self.assertEqual(source.count(dispatch), 1)
        self.script.write_text(source.replace(dispatch, STUBS + "\n" + dispatch), encoding="utf-8")
        self.env = {
            k: v for k, v in os.environ.items()
            if not k.startswith(("CMUX_", "GITHUB_", "NX_", "ARCHS"))
        }
        self.env.update(
            CMUX_TUI_TREE_KEY=KEY,
            CMUX_TUI_TREE_STORE=str(self.store),
            CMUX_TUI_PIN_BASE="https://fixture.invalid",
            FIXTURE_PUBLICATION=str(self.publication),
            FIXTURE_PUBLISHED_KEY=KEY,
            FIXTURE_DAEMON_SHA=DAEMON,
            FIXTURE_DOWNLOAD_LOG=str(self.log),
        )

    def put(self, relative, content):
        path = self.publication / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(content)

    def put_json(self, relative, content):
        self.put(relative, json.dumps(content).encode())

    def run_verb(self, target, verb, **extra):
        return subprocess.run(
            ["bash", str(self.script), verb],
            env={**self.env, "CMUX_TUI_TREE_TARGET": target, **extra},
            capture_output=True, text=True, timeout=20,
        )

    def output(self, target):
        directory = self.store / KEY
        if target != MAC:
            directory /= target
        return directory / ("acpmux.exe" if target == WIN else "acpmux")

    def windows(self, key=KEY, **changes):
        marker = {
            "schemaVersion": 1, "key": key, "sourceCommit": OWNER,
            "binaries": {
                f"cmux-tui-{WIN}.exe": DAEMON,
                f"cmux-tui-acpmux-{WIN}.exe": DIGEST,
            },
        }
        marker.update(changes)
        self.put_json(f"tree/{key}/completion-windows.json", marker)
        self.put(f"tree/{key}/cmux-tui-acpmux-{WIN}.exe", PAYLOAD)

    def unix(self, target, *, daemon=DAEMON, intel=False):
        self.put_json(f"tree/{KEY}/source.json", {"commit": OWNER})
        assets = {f"cmux-tui-{target}": daemon, f"cmux-tui-acpmux-{target}": DIGEST}
        if intel:
            assets["cmux-tui-acpmux-x86_64-apple-darwin"] = DIGEST
            self.put(f"{OWNER}/cmux-tui-acpmux-x86_64-apple-darwin", PAYLOAD)
        self.put_json(f"{OWNER}/manifest.json", {"binaries": assets})
        self.put(f"{OWNER}/cmux-tui-acpmux-{target}", PAYLOAD)

    def assert_fetch(self, target, **extra):
        result = self.run_verb(target, "fetch-acpmux", **extra)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        path = self.output(target)
        self.assertEqual(path.read_bytes(), PAYLOAD)
        self.assertEqual(path.with_name(path.name + ".sha256").read_text().strip(), DIGEST)

    def assert_rejected(self, target, reason, **extra):
        result = self.run_verb(target, "fetch-acpmux", **extra)
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(reason, result.stderr)

    def test_linux_targets_use_their_own_manifest(self):
        for target in LINUX:
            with self.subTest(target=target):
                self.unix(target)
                self.assert_fetch(target)

    def test_linux_requires_same_daemon_digest(self):
        self.unix(LINUX[0], daemon="e" * 64)
        self.assert_rejected(LINUX[0], "does not attest")

    def test_mac_universal_fetch_still_fetches_intel(self):
        self.unix(MAC, intel=True)
        self.assert_fetch(MAC, CMUX_NEXT_ACPMUX_ARCHS="arm64 x86_64")
        self.assertEqual(self.output("x86_64-apple-darwin").read_bytes(), PAYLOAD)

    def test_explicit_intel_target_fetch(self):
        self.unix("x86_64-apple-darwin")
        self.assert_fetch("x86_64-apple-darwin")

    def test_windows_uses_windows_completion_without_unix_manifest(self):
        self.windows()
        self.assert_fetch(WIN)
        self.assertNotIn("/manifest.json", self.log.read_text())
        # A warm fetch rechecks the small attestation but avoids the binary.
        self.log.unlink()
        self.assert_fetch(WIN)
        self.assertEqual(self.log.read_text().splitlines(), [f"tree/{KEY}/completion-windows.json"])
        self.output(WIN).write_bytes(b"corrupt")
        self.assert_fetch(WIN)

    def test_windows_compatibility_publication(self):
        self.windows(COMPAT)
        self.assert_fetch(WIN, FIXTURE_PUBLISHED_KEY=COMPAT)

    def test_windows_wrong_tree(self):
        self.windows()
        marker = self.publication / f"tree/{KEY}/completion-windows.json"
        data = json.loads(marker.read_text())
        data["key"] = COMPAT
        marker.write_text(json.dumps(data))
        self.assert_rejected(WIN, "does not identify the requested tree")

    def test_windows_wrong_daemon_digest(self):
        self.windows(binaries={
            f"cmux-tui-{WIN}.exe": "e" * 64,
            f"cmux-tui-acpmux-{WIN}.exe": DIGEST,
        })
        self.assert_rejected(WIN, "does not attest the selected daemon")

    def test_windows_missing_optional_companion(self):
        self.windows(binaries={f"cmux-tui-{WIN}.exe": DAEMON})
        self.assert_rejected(WIN, "no valid ACPmux digest")
        self.assertFalse(self.output(WIN).exists())

    def test_windows_wrong_bytes(self):
        self.windows()
        self.put(f"tree/{KEY}/cmux-tui-acpmux-{WIN}.exe", b"wrong bytes")
        self.assert_rejected(WIN, "does not match its Windows completion digest")
        self.assertFalse(self.output(WIN).exists())

    def test_windows_missing_completion(self):
        self.assert_rejected(WIN, "no Windows completion record")

    def test_windows_wrong_source_commit(self):
        self.windows(sourceCommit="invalid")
        self.assert_rejected(WIN, "does not identify a Windows source commit")

    def test_paths_match_fetch_targets(self):
        for target in (MAC, WIN, *LINUX, "x86_64-apple-darwin"):
            with self.subTest(target=target):
                result = self.run_verb(target, "acpmux-path")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), str(self.output(target)))


if __name__ == "__main__":
    unittest.main()
