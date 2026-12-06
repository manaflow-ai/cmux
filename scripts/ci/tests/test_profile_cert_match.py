#!/usr/bin/env python3
"""Unit tests for scripts/ci/check_profile_cert_match.py (Passkeys K5 / CMUX-2535)."""
import hashlib
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
SCRIPT = ROOT / "scripts/ci/check_profile_cert_match.py"


class ProfileCertMatchTest(unittest.TestCase):
    def _write_profile(self, directory: Path, certs: list[bytes]) -> Path:
        path = directory / "profile.plist"
        with path.open("wb") as fh:
            plistlib.dump({"DeveloperCertificates": certs}, fh)
        return path

    def test_matching_sha1_and_der_pass(self):
        cert_a = b"fake-der-certificate-alpha"
        cert_b = b"fake-der-certificate-beta"
        sha_b = hashlib.sha1(cert_b).hexdigest().upper()
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            profile = self._write_profile(d, [cert_a, cert_b])
            der_path = d / "leaf.der"
            der_path.write_bytes(cert_b)

            # Colon-separated lowercase SHA-1 matches
            colon_sha = ":".join(sha_b[i : i + 2] for i in range(0, 40, 2)).lower()
            r1 = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-sha1", colon_sha],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r1.returncode, 0, r1.stderr)
            self.assertIn(sha_b, r1.stdout)

            # DER leaf certificate matches
            r2 = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-der", str(der_path)],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r2.returncode, 0, r2.stderr)

    def test_mismatched_cert_fails_closed(self):
        cert_in_profile = b"profile-cert-old"
        cert_signing = b"signing-cert-rotated"
        sha_signing = hashlib.sha1(cert_signing).hexdigest().upper()
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            profile = self._write_profile(d, [cert_in_profile])
            r = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-sha1", sha_signing],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 1)
            self.assertIn("K5", r.stderr)
            self.assertIn(sha_signing, r.stderr)

    def test_missing_or_empty_developer_certificates_returns_exit_2(self):
        with tempfile.TemporaryDirectory() as tmp:
            d = Path(tmp)
            profile = self._write_profile(d, [])
            r = subprocess.run(
                [sys.executable, str(SCRIPT), "--profile-plist", str(profile), "--cert-sha1", "a" * 40],
                capture_output=True,
                text=True,
            )
            self.assertEqual(r.returncode, 2)


if __name__ == "__main__":
    unittest.main()
