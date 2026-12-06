#!/usr/bin/env python3
"""Verify that a signing certificate's SHA-1 appears in a provisioning profile's
DeveloperCertificates array (Passkeys K5 / CMUX-2535).

Prevents AppleMobileFileIntegrityError -413 ("No matching profile found") when a
Developer ID signing certificate rotates without regenerating the embedded
provisioning profile.
"""
import argparse
import hashlib
import plistlib
import re
import sys
from pathlib import Path

SHA1_RE = re.compile(r"^[0-9A-Fa-f]{40}$")


def normalize_sha1(value: str) -> str:
    cleaned = value.strip().replace(":", "").upper()
    if not SHA1_RE.fullmatch(cleaned):
        raise ValueError(f"not a 40-hex SHA-1 fingerprint: {value!r}")
    return cleaned


def profile_cert_sha1s(profile_plist_path: Path) -> list[str]:
    with profile_plist_path.open("rb") as fh:
        data = plistlib.load(fh)
    if not isinstance(data, dict):
        raise ValueError("provisioning profile plist root is not a dictionary")
    certs = data.get("DeveloperCertificates")
    if not isinstance(certs, list) or not certs:
        raise ValueError("provisioning profile has no DeveloperCertificates entries")
    fingerprints: list[str] = []
    for idx, entry in enumerate(certs):
        if not isinstance(entry, (bytes, bytearray)) or not entry:
            raise ValueError(f"DeveloperCertificates[{idx}] is not non-empty DER bytes")
        fingerprints.append(hashlib.sha1(entry).hexdigest().upper())
    return fingerprints


def cert_der_sha1(cert_path: Path) -> str:
    raw = cert_path.read_bytes()
    if not raw:
        raise ValueError(f"empty certificate DER file: {cert_path}")
    return hashlib.sha1(raw).hexdigest().upper()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--profile-plist", required=True, help="decoded provisioning profile plist path")
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--cert-sha1", help="signing certificate SHA-1 fingerprint (40 hex chars, colons allowed)")
    group.add_argument("--cert-der", help="path to leaf signing certificate in DER format")
    args = parser.parse_args(argv)

    try:
        allowed = profile_cert_sha1s(Path(args.profile_plist))
        target = normalize_sha1(args.cert_sha1) if args.cert_sha1 is not None else cert_der_sha1(Path(args.cert_der))
    except Exception as exc:  # noqa: BLE001
        print(f"check_profile_cert_match: invalid input: {exc}", file=sys.stderr)
        return 2

    if target not in allowed:
        print(
            f"error: signing certificate SHA-1 {target} is not in the provisioning profile's "
            f"DeveloperCertificates ({', '.join(allowed)}); regenerate the profile before shipping "
            "(plans/cmux-next/passkeys.md K5)",
            file=sys.stderr,
        )
        return 1

    print(f"profile DeveloperCertificates match signing cert SHA-1 {target}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
