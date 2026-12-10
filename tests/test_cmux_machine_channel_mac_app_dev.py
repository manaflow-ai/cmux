"""cmux-machine-channel.py --purpose mac-app-dev: a PR head's DEV try build payload (cmux app try N reads it first)."""
from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts/ci/cmux-machine-channel.py"
POINT = ROOT / "scripts/ci/cmux-machine-channel-point.sh"
COMMIT = "0123456789abcdef0123456789abcdef01234567"
FILES = "https://files.cmux.com/cmux-tui"


def payload(tmp: Path, purpose: str, name: str) -> subprocess.CompletedProcess:
    zip_path = tmp / "app.zip"
    zip_path.write_bytes(b"zip")
    return subprocess.run([sys.executable, str(SCRIPT), "payload", "--purpose", purpose, "--commit", COMMIT,
                           "--zip", str(zip_path), "--url", f"{FILES}/{COMMIT}/{name}", "--run-id", "7",
                           "--out", str(tmp / "payload.json")], capture_output=True, text=True, encoding="utf-8", stdin=subprocess.DEVNULL, timeout=300)


class MacAppDev(unittest.TestCase):
    def test_dev_payload_is_debug_at_its_own_zip(self):
        with tempfile.TemporaryDirectory() as tmp:
            done = payload(Path(tmp), "mac-app-dev", "mac-app-dev.zip")
            self.assertEqual(done.returncode, 0, done.stderr)
            got = json.loads((Path(tmp) / "payload.json").read_text(encoding="utf-8"))
        self.assertEqual(got["purpose"], "cmux-mac-app-build")
        self.assertEqual(got["configuration"], "debug")
        self.assertEqual(got["app"]["url"], f"{FILES}/{COMMIT}/mac-app-dev.zip")
        self.assertEqual(got["app"]["size"], 3)

    def test_dev_payload_refuses_the_release_zip_and_the_reverse(self):
        with tempfile.TemporaryDirectory() as tmp:
            self.assertNotEqual(payload(Path(tmp), "mac-app-dev", "mac-app-release.zip").returncode, 0)
            self.assertNotEqual(payload(Path(tmp), "mac-app", "mac-app-dev.zip").returncode, 0)

    def test_release_payload_is_unchanged(self):
        with tempfile.TemporaryDirectory() as tmp:
            done = payload(Path(tmp), "mac-app", "mac-app-release.zip")
            self.assertEqual(done.returncode, 0, done.stderr)
            got = json.loads((Path(tmp) / "payload.json").read_text(encoding="utf-8"))
        self.assertEqual(got["configuration"], "release")

    def test_point_writes_a_debug_payload_to_mac_app_dev_json(self):
        text = POINT.read_text(encoding="utf-8")
        self.assertIn('once="cmux-tui/$commit/mac-app-dev.json"', text)
        self.assertIn('if [[ "$configuration" == debug ]]; then', text)


if __name__ == "__main__":
    unittest.main()
