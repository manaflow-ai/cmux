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

    def test_payload_downloads_and_verifies_binaries_concurrently(self):
        import hashlib
        import importlib.util
        import threading
        from unittest import mock

        spec = importlib.util.spec_from_file_location("cmux_machine_channel_mod", SCRIPT)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            bins = root / "bins"
            bins.mkdir()
            bodies = {}
            for target in mod.TARGETS:
                for name in mod.NAMES:
                    pub = f"{name}-{target}"
                    data = f"bin:{pub}".encode()
                    (bins / pub).write_bytes(data)
                    bodies[pub] = data
            barrier = threading.Barrier(len(bodies), timeout=5.0)

            def fake_run(cmd, **kwargs):
                out_path = Path(cmd[cmd.index("-o") + 1])
                barrier.wait()
                out_path.write_bytes(bodies[out_path.name])
                return subprocess.CompletedProcess(cmd, 0)

            out_file = root / "payload.json"
            args = mock.MagicMock(
                commit=COMMIT, purpose="cloud-machine", zip=None, url=None, run_id=None,
                manifest=None, binaries_dir=str(bins), committed_at=1700000000,
                download_dir=str(root / "dl"), out=str(out_file), live_from=None,
                screen_sharing_helper=None, machine_path=False, channel=None,
                cargo_version=None, min_sequence=None, tree_key=None,
                rollout_pct=None, internal_pct=None, target=None,
            )
            with mock.patch.object(mod.subprocess, "run", side_effect=fake_run):
                mod.payload(args)
            got = json.loads(out_file.read_text(encoding="utf-8"))
            for target in mod.TARGETS:
                for name in mod.NAMES:
                    pub = f"{name}-{target}"
                    self.assertEqual(got["targets"][target][name]["sha256"], hashlib.sha256(bodies[pub]).hexdigest())
            self.assertEqual(list((root / "dl").iterdir()), [])


if __name__ == "__main__":
    unittest.main()
