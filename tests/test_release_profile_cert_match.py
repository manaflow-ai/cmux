#!/usr/bin/env python3
"""Unit tests for scripts/ci/check_profile_cert_match.py (Passkeys K5 / CMUX-2535)."""
from __future__ import annotations

import hashlib
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "scripts" / "ci" / "check_profile_cert_match.py"


class CheckProfileCertMatchTest(unittest.TestCase):
    def _write_profile(self, path: Path, certs: list[object]) -> None:
        with path.open("wb") as fh:
            plistlib.dump(
                {
                    "AppIDName": "cmux",
                    "ProvisionsAllDevices": True,
                    "DeveloperCertificates": certs,
                },
                fh,
            )

    def test_matching_cert_sha1_and_der_pass(self) -> None:
        cert_a = b"mock-der-cert-alpha"
        cert_b = b"mock-der-cert-beta"
        sha_b = hashlib.sha1(cert_b).hexdigest().upper()
        colon_b = ":".join(sha_b[i : i + 2] for i in range(0, len(sha_b), 2))
        with tempfile.TemporaryDirectory() as td:
            profile = Path(td) / "profile.plist"
            cert_der = Path(td) / "cert0"
            self._write_profile(profile, [cert_a, cert_b])
            cert_der.write_bytes(cert_b)

            r1 = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-sha1", colon_b.lower()],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn(sha_b, r1.stdout)

            r2 = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-der", str(cert_der)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)

    def test_mismatched_cert_fails_with_exit_1(self) -> None:
        cert_old = b"mock-der-cert-old-rotated-out"
        cert_new = b"mock-der-cert-new-signer"
        sha_new = hashlib.sha1(cert_new).hexdigest().upper()
        with tempfile.TemporaryDirectory() as td:
            profile = Path(td) / "profile.plist"
            self._write_profile(profile, [cert_old])

            r = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-sha1", sha_new],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 1)
            self.assertIn("not in the provisioning profile's DeveloperCertificates", r.stderr)
            self.assertIn("K5", r.stderr)

    def test_invalid_inputs_exit_2(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            empty_certs = td_path / "empty_certs.plist"
            self._write_profile(empty_certs, [])
            non_dict = td_path / "non_dict.plist"
            with non_dict.open("wb") as fh:
                plistlib.dump(["not", "a", "dict"], fh)
            bad_entry = td_path / "bad_entry.plist"
            self._write_profile(bad_entry, ["not-bytes"])
            valid_profile = td_path / "valid.plist"
            self._write_profile(valid_profile, [b"cert-bytes"])
            empty_der = td_path / "empty.der"
            empty_der.write_bytes(b"")

            for args in (
                ["--profile-plist", str(empty_certs), "--cert-sha1", "a" * 40],
                ["--profile-plist", str(non_dict), "--cert-sha1", "a" * 40],
                ["--profile-plist", str(bad_entry), "--cert-sha1", "a" * 40],
                ["--profile-plist", str(valid_profile), "--cert-sha1", ""],
                ["--profile-plist", str(valid_profile), "--cert-sha1", "not-hex"],
                ["--profile-plist", str(valid_profile), "--cert-der", str(empty_der)],
                ["--profile-plist", str(valid_profile), "--cert-der", str(td_path / "missing.der")],
            ):
                r = subprocess.run([sys.executable, str(SCRIPT), *args], capture_output=True, text=True)
                self.assertEqual(r.returncode, 2, f"expected exit 2 for {args}, got {r.returncode}: {r.stderr}")


if __name__ == "__main__":
    unittest.main()
