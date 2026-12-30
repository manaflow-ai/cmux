#!/usr/bin/env python3
"""Regression test: relayed OSError(65) EHOSTUNREACH bails out quickly instead of looping 30 min."""
import errno
import http.client
import importlib.util
import json
import os
import subprocess
import tempfile
import threading
import types
import time
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[3]
SH = ROOT / "scripts/measure/screen-share-vs-pair.sh"
VS = ROOT / "cmux-tui/crates/cmux-rd-host/scripts/screen-share-vs.py"


class EHostUnreachTests(unittest.TestCase):
    def test_script_matches_relayed_oserror_65_and_localnet_denied(self):
        text = SH.read_text()
        samples = [
            "URLError: <urlopen error [Errno 65] No route to host>",
            """HTTP 502 {"relay": "http://172.20.21.254:4181: URLError(OSError(65, 'No route to host'))"}""",
            """HTTP 502 {"relay": "http://172.20.21.254:4181: <urlopen error [Errno 65] No route to host> (URLError(OSError(65, 'No route to host')))"}""",
        ]
        self.assertIn("OSError(65,", text)
        self.assertIn("No route to host", text)
        self.assertIn("relay_localnet", text)
        matcher = 'got="$1"; [[ "$got" == *"Errno 65"* || "$got" == *"OSError(65,"* || "$got" == *"No route to host"* ]]'
        for sample in samples:
            rc = subprocess.run(["bash", "-c", matcher, "_", sample], check=False).returncode
            self.assertEqual(rc, 0, f"did not match EHOSTUNREACH sample: {sample}")
        non_unreach = """HTTP 502 {"relay": "http://172.20.21.254:4181: ConnectionRefusedError(61, 'Connection refused')"}"""
        rc = subprocess.run(["bash", "-c", matcher, "_", non_unreach], check=False).returncode
        self.assertNotEqual(rc, 0, "Connection refused must not be treated as EHOSTUNREACH")

    def test_peer_relay_502_includes_str_and_repr_with_errno_65(self):
        spec = importlib.util.spec_from_file_location("screen_share_vs", VS)
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        with tempfile.TemporaryDirectory() as td:
            port_file = os.path.join(td, "relay.port")

            args = types.SimpleNamespace(to="http://127.0.0.1:4181", port_file=port_file)

            err = urllib.error.URLError(OSError(65, "No route to host"))
            with mock.patch("urllib.request.urlopen", side_effect=err):
                t = threading.Thread(target=mod.cmd_peer_relay, args=(args,), daemon=True)
                t.start()
                deadline = time.time() + 5
                port = None
                while time.time() < deadline:
                    if os.path.exists(port_file):
                        port = int(Path(port_file).read_text().strip())
                        break
                    time.sleep(0.05)
                self.assertIsNotNone(port, "peer-relay did not write port file")
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
                conn.request("POST", "/run", body=b"{}", headers={"Content-Type": "application/json"})
                resp = conn.getresponse()
                body = json.loads(resp.read().decode())
                conn.close()
                self.assertEqual(resp.status, 502)
                self.assertIn("Errno 65", body["relay"])
                self.assertIn("OSError(65,", body["relay"])
                self.assertIn("No route to host", body["relay"])


    def test_leg_loop_breaks_immediately_on_localnet_denied(self):
        text = SH.read_text()
        self.assertIn('"localnet": "denied"', text)
        self.assertIn("SSVP stopping remaining legs after $kind: macOS Local Network privacy denied", text)
        with tempfile.TemporaryDirectory() as td:
            probe = r"""
set -u
work="$1"; mode="$2"; rc=0; ran=""
for kind in key click scroll clipboard; do
  ran="${ran:+$ran,}$kind"
  if [[ "$mode" == "denied" ]]; then
    printf '{"localnet": {"viewer": {"localnet": "denied"}}}
' >"$work/run-$kind.jsonl"
    leg=1
  else
    printf '{"error": "transient"}
' >"$work/run-$kind.jsonl"
    leg=1
  fi
  if [[ "$leg" != 0 ]]; then
    rc=$leg
    if grep -q '"localnet": "denied"' "$work/run-$kind.jsonl" 2>/dev/null; then
      break
    fi
  fi
done
printf "%s|%s" "$rc" "$ran"
"""
            denied = subprocess.run(["bash", "-c", probe, "_", td, "denied"], capture_output=True, text=True, check=True)
            self.assertEqual(denied.stdout, "1|key")
            transient = subprocess.run(["bash", "-c", probe, "_", td, "transient"], capture_output=True, text=True, check=True)
            self.assertEqual(transient.stdout, "1|key,click,scroll,clipboard")

if __name__ == "__main__":
    unittest.main()
