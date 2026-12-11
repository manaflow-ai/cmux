#!/usr/bin/env python3
"""scripts/ci/check_classical_crypto.py: a new classical-only signature or key exchange fails unless the file is on
the allowlist with a reason and a deadline; a passed deadline fails the weekly --deadlines run."""

from __future__ import annotations

import datetime as dt
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/check_classical_crypto.py"
spec = importlib.util.spec_from_file_location("check_classical_crypto", SCRIPT)
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


def repo(files: dict[str, str]) -> Path:
    root = Path(tempfile.mkdtemp())
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    subprocess.run(["git", "init", "-q", str(root)], check=True)
    subprocess.run(["git", "-C", str(root), "add", "-A"], check=True)
    return root


class ClassicalCryptoTest(unittest.TestCase):
    def test_each_family_is_found(self) -> None:
        root = repo({
            "a.swift": "let k = Curve25519.Signing.PrivateKey()\nlet e = P256.KeyAgreement.PrivateKey()\nlet p = P384.Signing.PrivateKey()\n",
            "b.rs": "use ring::signature::ED25519;\nuse x25519_dalek::PublicKey;\nlet n = snow::Builder::new(p);\n",
            "c.ts": 'await importKey("raw", raw, { name: "ECDSA", namedCurve: "P-256" })\nsetProtectedHeader({ alg: "EdDSA" })\nsetProtectedHeader({ alg: "ES384" })\nsetProtectedHeader({ alg: "PS256" })\n',
            "d.py": "from cryptography.hazmat.primitives.asymmetric.ed25519 import Ed25519PrivateKey\n",
            "e.go": 'import "crypto/ed25519"\n',
            "f.sh": "openssl genpkey -algorithm X25519\nopenssl genpkey -algorithm RSA\n",
        })
        found = check.counts(root)
        self.assertEqual(found, {"a.swift": 3, "b.rs": 3, "c.ts": 4, "d.py": 1, "e.go": 1, "f.sh": 2})

    def test_apple_seckey_node_rsa_and_cli_keygen_blind_spots_are_caught(self) -> None:
        root = repo({
            "sec.swift": "SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, data, &err)\nlet t = kSecAttrKeyTypeRSA\n",
            "node.ts": 'crypto.generateKeyPairSync("ed25519", opts)\nawait subtle.sign({ name: "RSA-PSS" }, k, d)\n',
            "ring_rsa.rs": "let alg = &ring::signature::RSA_PSS_2048_8192_SHA256;\n",
            "gen.sh": "ssh-keygen -t ed25519 -f out\nopenssl genrsa -out k.pem 2048\nopenssl ecparam -name P-256\n",
            "go_rsa.go": 'import (\n\t"crypto/rsa"\n\t"crypto/ecdsa"\n)\n',
            "py_x.py": "from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PublicKey\n",
        })
        found = check.counts(root)
        self.assertEqual(found, {"sec.swift": 3, "node.ts": 2, "ring_rsa.rs": 1, "gen.sh": 3, "go_rsa.go": 2, "py_x.py": 1})

    def test_invalid_allowlist_entries_are_rejected(self) -> None:
        self.assertTrue(check.validate_allowlist({"a.rs": {"count": 0, "reason": "ok", "deadline": "2027-12-31"}}))
        self.assertTrue(check.validate_allowlist({"a.rs": {"count": 1, "reason": "  ", "deadline": "2027-12-31"}}))
        self.assertTrue(check.validate_allowlist({"a.rs": {"count": 1, "reason": "ok", "deadline": "not-a-date"}}))
        self.assertEqual(check.validate_allowlist({"a.rs": {"count": 1, "reason": "ok", "deadline": "2027-12-31"}}), [])

    def test_tests_docs_and_vendored_code_are_exempt(self) -> None:
        root = repo({"x/tests/t.rs": "ED25519", "x/src/foo_tests.rs": "ED25519", "README.md": "Ed25519KeyPair",
                     "vendor/z.rs": "ED25519", "tests/test_a.py": "Ed25519PrivateKey"})
        self.assertEqual(check.counts(root), {})

    def test_a_new_file_or_a_higher_count_fails(self) -> None:
        allow = {"a.rs": {"count": 1, "reason": "r", "deadline": "2099-01-01"}}
        self.assertEqual(check.problems({"a.rs": 1}, allow), [])
        self.assertEqual(len(check.problems({"a.rs": 2}, allow)), 1)
        self.assertIn("not on the allowlist", check.problems({"b.rs": 1}, allow)[0])

    def test_a_passed_deadline_is_overdue(self) -> None:
        allow = {"a.rs": {"count": 1, "reason": "move to ML-DSA-87", "deadline": "2027-06-30"}}
        self.assertEqual(check.overdue(allow, dt.date(2027, 6, 30)), [])
        self.assertEqual(len(check.overdue(allow, dt.date(2027, 7, 1))), 1)

    def test_every_allowlist_entry_has_a_reason_and_a_date(self) -> None:
        for rel, entry in check.load().items():
            self.assertTrue(entry["reason"].strip(), rel)
            dt.date.fromisoformat(entry["deadline"])
            self.assertGreater(entry["count"], 0, rel)

    def test_the_tree_passes(self) -> None:
        result = subprocess.run([sys.executable, str(SCRIPT)], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


if __name__ == "__main__":
    unittest.main()
