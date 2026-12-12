#!/usr/bin/env python3
"""scripts/cmux-next/cloud-journey-prebuilt-tui.py: a failed cmux-tui build no longer fails the Cloud journey.

The journey takes the commit's own published build, else the Cloud machine channel's (the last green), each checked
against its manifest's sha256; with neither it exits 3 (the journey is not run). main's
tests/test_cloud_journey_prod_not_run.py checks the workflow side.
"""

from __future__ import annotations

import base64
import hashlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
import urllib.error
from contextlib import redirect_stderr
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "cmux-next" / "cloud-journey-prebuilt-tui.py"
spec = importlib.util.spec_from_file_location("prebuilt_tui", SCRIPT)
assert spec and spec.loader
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

BASE = "https://files.example/cmux-tui"
TARGET = "x86_64-unknown-linux-musl"
HEAD = "a" * 40
GREEN = "b" * 40


def channel(commit: str, blob: bytes, sha: str | None = None) -> bytes:
    payload = {"commit": commit, "targets": {TARGET: {"cmux-tui": {"url": f"{BASE}/{commit}/machine/cmux-tui-{TARGET}", "sha256": sha or hashlib.sha256(blob).hexdigest()}}}}
    return json.dumps({"payload": base64.b64encode(json.dumps(payload).encode()).decode(), "schema": 1}).encode()


def fetcher(files: dict[str, bytes]):
    def fetch(url: str) -> bytes:
        if url not in files:
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)  # type: ignore[arg-type]
        return files[url]

    return fetch


class PickTests(unittest.TestCase):
    def run_pick(self, files: dict[str, bytes]):
        with tempfile.TemporaryDirectory() as d, redirect_stderr(io.StringIO()):
            got = mod.pick(HEAD, d, TARGET, BASE, fetcher(files), log=lambda *a, **k: None)
            data = Path(got["path"]).read_bytes() if got else None
            mode = os.stat(got["path"]).st_mode & 0o777 if got else None
        return got, data, mode

    def test_takes_the_commits_own_build_first(self):
        own, green = b"own build", b"green build"
        files = {
            f"{BASE}/{HEAD}/manifest.json": json.dumps({"commit": HEAD, "binaries": {f"cmux-tui-{TARGET}": hashlib.sha256(own).hexdigest()}}).encode(),
            f"{BASE}/{HEAD}/cmux-tui-{TARGET}": own,
            f"{BASE}/channels/cloud-machine.json": channel(GREEN, green),
            f"{BASE}/{GREEN}/machine/cmux-tui-{TARGET}": green,
        }
        got, data, mode = self.run_pick(files)
        self.assertEqual((got["source"], got["commit"], data, mode), ("commit", HEAD, own, 0o755))

    def test_falls_back_to_the_channels_last_green(self):
        green = b"green build"
        files = {f"{BASE}/channels/cloud-machine.json": channel(GREEN, green), f"{BASE}/{GREEN}/machine/cmux-tui-{TARGET}": green}
        got, data, _ = self.run_pick(files)
        self.assertEqual((got["source"], got["commit"], data), ("last-green", GREEN, green))

    def test_a_sha_mismatch_is_never_used(self):
        own = b"own build"
        files = {
            f"{BASE}/{HEAD}/manifest.json": json.dumps({"commit": HEAD, "binaries": {f"cmux-tui-{TARGET}": "0" * 64}}).encode(),
            f"{BASE}/{HEAD}/cmux-tui-{TARGET}": own,
            f"{BASE}/channels/cloud-machine.json": channel(GREEN, b"x", sha="1" * 64),
            f"{BASE}/{GREEN}/machine/cmux-tui-{TARGET}": b"tampered",
        }
        got, _, _ = self.run_pick(files)
        self.assertIsNone(got)

    def test_nothing_published_is_not_available(self):
        with tempfile.TemporaryDirectory() as d, redirect_stderr(io.StringIO()):
            self.assertIsNone(mod.pick(HEAD, d, TARGET, BASE, fetcher({}), log=lambda *a, **k: None))
        self.assertEqual(mod.NOT_AVAILABLE, 3)

    def test_refuses_a_channel_url_off_the_base(self):
        payload = {"commit": GREEN, "targets": {TARGET: {"cmux-tui": {"url": "https://elsewhere.example/x", "sha256": "0" * 64}}}}
        signed = json.dumps({"payload": base64.b64encode(json.dumps(payload).encode()).decode()}).encode()
        self.assertIsNone(mod.channel_candidate(BASE, TARGET, fetcher({f"{BASE}/channels/cloud-machine.json": signed})))


if __name__ == "__main__":
    unittest.main()
