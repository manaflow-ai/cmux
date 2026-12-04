#!/usr/bin/env python3
"""scripts/cmux-next/web-ota-pointer.py signs and verifies with an OpenSSL 3 `openssl`, not the first one on PATH.

A Mac's /usr/bin/openssl is LibreSSL 3.3.6, which reads no ed25519 key ("unsupported algorithm"). On a signing
Mac whose PATH led with it, every NIGHTLY store package signature failed ("the signing key ... is not an
ed25519 private key") and the nightly never reached its compile. Here a fake LibreSSL `openssl` leads PATH and
a real OpenSSL 3 comes later: signing and verifying must take the later one. A refusal names the openssl it
ran and its version, never the key file's path or contents.
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/cmux-next/web-ota-pointer.py"
KEGS = ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl")
FAKE_LIBRESSL = """#!/bin/sh
if [ "$1" = version ]; then echo "LibreSSL 3.3.6"; exit 0; fi
echo "error:06FFF09C:digital envelope routines:CRYPTO_internal:unsupported algorithm" >&2
exit 1
"""


def real_openssl3() -> str | None:
    """A working OpenSSL 3 `openssl` on this machine, or None."""
    for path in (shutil.which("openssl"), *KEGS):
        if not path or not os.access(path, os.X_OK):
            continue
        out = subprocess.run([path, "version"], capture_output=True, text=True).stdout
        if out.startswith("OpenSSL ") and int(out.split()[1].split(".")[0]) >= 3:
            return path
    return None


class OpenSSL3Test(unittest.TestCase):
    def setUp(self) -> None:
        self.openssl = real_openssl3()
        if self.openssl is None:
            self.skipTest("no OpenSSL 3 openssl on this machine")
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        fake_dir = self.tmp / "libressl"
        fake_dir.mkdir()
        self.fake = fake_dir / "openssl"
        self.fake.write_text(FAKE_LIBRESSL)
        self.fake.chmod(self.fake.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
        self.pem = self.tmp / "key.pem"
        subprocess.run([self.openssl, "genpkey", "-algorithm", "ed25519", "-out", str(self.pem)], check=True,
                       capture_output=True)
        der = subprocess.run([self.openssl, "pkey", "-in", str(self.pem), "-pubout", "-outform", "DER"],
                             check=True, capture_output=True).stdout
        raw = der[-32:]
        self.keys = self.tmp / "keys.json"
        self.keys.write_text(json.dumps({"keys": [{"id": hashlib.sha256(raw).hexdigest()[:16],
                                                   "ed25519": base64.b64encode(raw).decode()}]}))
        self.payload = self.tmp / "payload.json"
        self.payload.write_bytes(json.dumps({"schema": 1, "channel": "nightly", "commit": "1" * 40},
                                            sort_keys=True, separators=(",", ":")).encode())
        # LibreSSL first, the real OpenSSL 3 after it: the order a signing Mac's PATH had.
        self.env = {k: v for k, v in os.environ.items() if k != "CMUX_OPENSSL"}
        self.env["PATH"] = os.pathsep.join([str(fake_dir), str(Path(self.openssl).parent)])

    def run_pointer(self, *argv: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(SCRIPT), *argv], capture_output=True, text=True,
                              env=env or self.env)

    def test_signs_and_verifies_past_a_libressl_first_on_path(self) -> None:
        pointer = self.tmp / "pointer.json"
        signed = self.run_pointer("sign", "--payload", str(self.payload), "--key", str(self.pem),
                                  "--keys", str(self.keys), "--out", str(pointer))
        self.assertEqual(signed.returncode, 0, signed.stderr)
        verified = self.run_pointer("verify", "--pointer", str(pointer), "--keys", str(self.keys),
                                    "--channel", "nightly")
        self.assertEqual(verified.returncode, 0, verified.stderr)
        self.assertEqual(json.loads(verified.stdout)["commit"], "1" * 40)

    def test_an_unreadable_key_is_refused_naming_openssl_never_the_key(self) -> None:
        secret = "SECRET-KEY-MATERIAL-7f3a"
        bad = self.tmp / "store-signing-key-0600.pem"
        bad.write_text(f"-----BEGIN PRIVATE KEY-----\n{secret}\n-----END PRIVATE KEY-----\n")
        out = self.run_pointer("sign", "--payload", str(self.payload), "--key", str(bad), "--keys", str(self.keys),
                               "--out", str(self.tmp / "never.json"))
        self.assertNotEqual(out.returncode, 0)
        self.assertIn("not an ed25519 private key", out.stderr)
        version = " ".join(subprocess.run([self.openssl, "version"], capture_output=True, text=True).stdout.split()[:2])
        self.assertIn(f"{self.openssl} ({version})", out.stderr)
        for leaked in (secret, bad.name, str(bad)):
            self.assertNotIn(leaked, out.stderr + out.stdout)

    def test_a_libressl_cmux_openssl_is_refused_by_name_and_version(self) -> None:
        env = dict(self.env, CMUX_OPENSSL=str(self.fake))
        out = self.run_pointer("sign", "--payload", str(self.payload), "--key", str(self.pem), "--keys",
                               str(self.keys), "--out", str(self.tmp / "never.json"), env=env)
        self.assertNotEqual(out.returncode, 0)
        self.assertIn(str(self.fake), out.stderr)
        self.assertIn("LibreSSL 3.3.6", out.stderr)
        self.assertIn("OpenSSL 3.0 or newer", out.stderr)
        self.assertNotIn(self.pem.read_text().splitlines()[1], out.stderr)
        self.assertFalse((self.tmp / "never.json").exists())

    def test_cmux_openssl_names_the_binary(self) -> None:
        env = dict(self.env, CMUX_OPENSSL=self.openssl, PATH=str(self.fake.parent))
        pointer = self.tmp / "pointer.json"
        out = self.run_pointer("sign", "--payload", str(self.payload), "--key", str(self.pem), "--keys",
                               str(self.keys), "--out", str(pointer), env=env)
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertTrue(pointer.exists())


if __name__ == "__main__":
    unittest.main()
