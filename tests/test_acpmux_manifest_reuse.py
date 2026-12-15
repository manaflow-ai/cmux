#!/usr/bin/env python3
"""A cold same-tree ACPmux fetch uses its already validated commit manifest."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/cmux-next/pin-cmux-tui.sh"
OWNER = "a" * 40
KEY = "b" * 40
ARM = "aarch64-apple-darwin"
INTEL = "x86_64-apple-darwin"
DAEMON_SHA = "c" * 64
PAYLOADS = {ARM: b"arm64 fixture", INTEL: b"intel fixture"}


def digest(payload):
    return hashlib.sha256(payload).hexdigest()


def function(source, name):
    start = source.index(f"\n{name}() {{") + 1 if f"\n{name}() {{" in source else source.index(f"{name}() {{")
    end = source.index("\n}", start) + 2
    return source[start:end]


HARNESS = r'''
set -euo pipefail
BASE=https://fixture.invalid
GATE_TARGET=aarch64-apple-darwin
checkout_tree_key() { echo "$KEY"; }
checkout_legacy_tree_key() { echo "$KEY"; }
host_tree_target() { echo "$GATE_TARGET"; }
refuse_dirty_source() { :; }
refuse_unpushed_source() { :; }
require_target_in_tree() { :; }
wait_for_tree() { published="$DAEMON_SHA"; published_key="$KEY"; }
exe_suffix() { :; }
tree_dir() {
  if [[ "$TARGET" == "$GATE_TARGET" ]]; then echo "$STORE/$1";
  else echo "$STORE/$1/$TARGET"; fi
}
acpmux_wants_x86_64() { [[ "$UNIVERSAL" == 1 ]]; }
sha256_of() { python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())' "$1"; }
download() {
  local relative="${1#"$BASE/"}"
  printf '%s\n' "$relative" >> "$REQUESTS"
  cp "$FIXTURES/$relative" "$2"
}
fetch_tree_acpmux
'''


class AcpmuxManifestReuse(unittest.TestCase):
    def run_fetch(self, *, universal=False, bad_daemon=False, bad_payload=False):
        source = SCRIPT.read_text(encoding="utf-8")
        functions = "\n".join(function(source, n) for n in (
            "fetch_tree_companion", "fetch_tree_companions", "fetch_tree_acpmux"))
        with tempfile.TemporaryDirectory() as raw:
            root = Path(raw)
            fixtures = root / "fixtures"
            (fixtures / "tree" / KEY).mkdir(parents=True)
            (fixtures / OWNER).mkdir()
            (fixtures / "tree" / KEY / "source.json").write_text(json.dumps({"commit": OWNER}))
            manifest = {"cmux-tui-" + ARM: "d" * 64 if bad_daemon else DAEMON_SHA}
            for arch, payload in PAYLOADS.items():
                asset = "cmux-tui-acpmux-" + arch
                manifest[asset] = digest(payload)
                (fixtures / OWNER / asset).write_bytes(b"corrupt" if bad_payload and arch == ARM else payload)
            (fixtures / OWNER / "manifest.json").write_text(json.dumps({"binaries": manifest}))
            requests, store = root / "requests", root / "store"
            env = dict(os.environ, KEY=KEY, DAEMON_SHA=DAEMON_SHA, FIXTURES=str(fixtures),
                       REQUESTS=str(requests), STORE=str(store), UNIVERSAL="1" if universal else "0",
                       BASH_ENV="")
            result = subprocess.run(["bash", "-c", functions + "\n" + HARNESS], env=env,
                                    capture_output=True, text=True, timeout=20)
            arm = store / KEY / "acpmux"
            intel = store / KEY / INTEL / "acpmux"
            return (result, requests.read_text().splitlines(),
                    arm.read_bytes() if arm.exists() else None,
                    intel.read_bytes() if intel.exists() else None)

    def test_cold_arm64_fetch_uses_one_manifest(self):
        result, requests, arm, intel = self.run_fetch()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(arm, PAYLOADS[ARM])
        self.assertIsNone(intel)
        self.assertEqual(requests.count(f"{OWNER}/manifest.json"), 1)

    def test_universal_fetch_uses_the_same_manifest_for_both_slices(self):
        result, requests, arm, intel = self.run_fetch(universal=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((arm, intel), (PAYLOADS[ARM], PAYLOADS[INTEL]))
        self.assertEqual(requests.count(f"{OWNER}/manifest.json"), 1)

    def test_daemon_mismatch_still_refuses_companion(self):
        result, requests, arm, _ = self.run_fetch(bad_daemon=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not attest", result.stderr)
        self.assertNotIn(f"{OWNER}/cmux-tui-acpmux-{ARM}", requests)
        self.assertIsNone(arm)

    def test_payload_mismatch_still_refuses_install(self):
        result, _, arm, _ = self.run_fetch(bad_payload=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("does not match its manifest", result.stderr)
        self.assertIsNone(arm)


if __name__ == "__main__":
    unittest.main()
