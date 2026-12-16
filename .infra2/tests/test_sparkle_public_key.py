#!/usr/bin/env python3
"""scripts/ci/sparkle_public_key.py derives what derive_sparkle_public_key.swift does, with no compile.

The nightly signer derives the Sparkle public key with it, so build-sign-notarize-nightly needs no Xcode
(RFD 0217, Leo 2026-12-11: "signer only signs, compile anywhere"). Checked against RFC 8032 7.1 test
vectors and the swift helper's own fixed seed (tests/test_derive_sparkle_public_key.sh).
"""

from __future__ import annotations

import base64
import subprocess
import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts" / "ci"))
import sparkle_public_key as spk  # noqa: E402

SCRIPT = ROOT / "scripts" / "ci" / "sparkle_public_key.py"
STEP = ROOT / "scripts" / "ci" / "nightly-steps" / "derive-sparkle-public-key.sh"

# RFC 8032 section 7.1, TEST 1, 2, 3 and 1024: (secret key, public key), hex.
RFC8032 = [
    ("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
     "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"),
    ("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
     "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c"),
    ("c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7",
     "fc51cd8e6218a1a38da47ed00230f0580816ed13ba3303ac5deb911548908025"),
    ("f5e5767cf153319517630f226876b86c8160cc583bc013744c6bf255f5cc0ee5",
     "278117fc144c72340f67d0f2316e8386ceffbf2b2428c9c51fef7c597f1d426e"),
]


def run(stdin: str, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run([sys.executable, str(SCRIPT), *args], input=stdin, capture_output=True, text=True,
                          timeout=30)


class SparklePublicKey(unittest.TestCase):
    def test_rfc8032_vectors(self) -> None:
        for seed, public in RFC8032:
            with self.subTest(seed=seed[:8]):
                self.assertEqual(spk.public_key(bytes.fromhex(seed)).hex(), public)

    def test_the_swift_helpers_fixed_seed(self) -> None:
        done = run("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n", "--stdin")
        self.assertEqual((done.returncode, done.stdout.strip()), (0, "O2onvM62pC1io6jQKm8Nc2UyFXcd4kOmOsBIoYtZ2ik="))

    def test_unpadded_base64_is_padded(self) -> None:
        self.assertEqual(spk.derive("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"),
                         "O2onvM62pC1io6jQKm8Nc2UyFXcd4kOmOsBIoYtZ2ik=")

    def test_the_old_96_byte_key_carries_its_public_key(self) -> None:
        public = bytes(range(32))
        key = base64.b64encode(bytes(64) + public).decode()
        self.assertEqual(spk.derive(key), base64.b64encode(public).decode())

    def test_bad_input_fails(self) -> None:
        for text in ("", "not base64!", base64.b64encode(bytes(31)).decode()):
            with self.subTest(text=text):
                self.assertEqual(run(text, "--stdin").returncode, 1)

    def test_the_key_is_never_an_argument(self) -> None:
        done = run("", "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=")
        self.assertEqual(done.returncode, 1)
        self.assertNotIn("O2onvM62", done.stdout)

    def test_the_nightly_step_compiles_nothing(self) -> None:
        step = STEP.read_text()
        self.assertNotIn("swift ", step)
        self.assertIn("sparkle_public_key.py", step)


if __name__ == "__main__":
    unittest.main()
