#!/usr/bin/env python3
"""scripts/cmux-next/web-ota-pointer.py signs every envelope with ed25519 and, when the keys file names an
ML-DSA-87 partner, with ML-DSA-87 too (cmux-tui/crates/cmux-signed-envelope/src/hybrid.rs reads both).

A signer must never publish a file its readers refuse: a keys file whose partner is `required` makes `sign`
fail without the ML-DSA-87 key, and `verify` holds a file to the same rules as the Rust reader (a present
ML-DSA-87 signature must check; a required one must be present). Needs OpenSSL 3.5 or newer (ML-DSA).
"""

from __future__ import annotations

import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/cmux-next/web-ota-pointer.py"
KEGS = ("/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl",
        "/opt/homebrew/bin/openssl")
ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")


def openssl_with_ml_dsa() -> str | None:
    for path in (os.environ.get("CMUX_OPENSSL"), shutil.which("openssl"), *KEGS):
        if not path or not os.access(path, os.X_OK):
            continue
        out = subprocess.run([path, "version"], capture_output=True, text=True).stdout
        match = re.match(r"OpenSSL (\d+)\.(\d+)", out)
        if match and (int(match.group(1)), int(match.group(2))) >= (3, 5):
            return path
    return None


class HybridSignTest(unittest.TestCase):
    def setUp(self) -> None:
        self.openssl = openssl_with_ml_dsa()
        if self.openssl is None:
            self.skipTest("no OpenSSL 3.5+ openssl on this machine")
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.ed = self.tmp / "ed.pem"
        self.pq = self.tmp / "pq.pem"
        self.run_openssl("genpkey", "-algorithm", "ed25519", "-out", str(self.ed))
        self.run_openssl("genpkey", "-algorithm", "ML-DSA-87", "-out", str(self.pq))
        ed_raw = self.run_openssl("pkey", "-in", str(self.ed), "-pubout", "-outform", "DER")[len(ED25519_SPKI_PREFIX):]
        pq_raw = self.run_openssl("pkey", "-in", str(self.pq), "-pubout", "-outform", "DER")[-2592:]
        self.ed_id = hashlib.sha256(ed_raw).hexdigest()[:16]
        self.pq_id = hashlib.sha256(pq_raw).hexdigest()[:16]
        self.ed_raw, self.pq_raw = ed_raw, pq_raw
        self.payload = self.tmp / "payload.json"
        self.payload.write_text(json.dumps({"schema": 1, "purpose": "cmux-test"}))
        self.env = {**os.environ, "CMUX_OPENSSL": self.openssl}
        self.env.pop("CMUX_PQ_SIGNING_KEY", None)

    def run_openssl(self, *argv: str) -> bytes:
        return subprocess.run([self.openssl, *argv], check=True, capture_output=True).stdout

    def keys(self, required: bool | None) -> Path:
        entry = {"id": self.ed_id, "ed25519": base64.b64encode(self.ed_raw).decode()}
        if required is not None:
            entry["ml_dsa_87"] = {"id": self.pq_id, "key": base64.b64encode(self.pq_raw).decode(),
                                  "required": required}
        path = self.tmp / f"keys-{required}.json"
        path.write_text(json.dumps({"keys": [entry]}))
        return path

    def script(self, *argv: str, env: dict | None = None) -> subprocess.CompletedProcess:
        return subprocess.run([sys.executable, str(SCRIPT), *argv], capture_output=True, text=True,
                              env=env or self.env)

    def sign(self, keys: Path, *extra: str, env: dict | None = None) -> tuple[subprocess.CompletedProcess, Path]:
        out = self.tmp / "out.json"
        out.unlink(missing_ok=True)
        result = self.script("sign", "--payload", str(self.payload), "--key", str(self.ed), "--keys", str(keys),
                             "--out", str(out), *extra, env=env)
        return result, out

    def test_signs_with_both_keys_and_verifies(self) -> None:
        keys = self.keys(required=True)
        result, out = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        signatures = json.loads(out.read_text())["signatures"]
        self.assertEqual({s["key_id"] for s in signatures}, {self.ed_id, self.pq_id})
        pq = next(s for s in signatures if s["key_id"] == self.pq_id)
        self.assertEqual(pq["alg"], "ml-dsa-87")
        self.assertEqual(len(base64.b64decode(pq["sig"])), 4627)
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys))
        self.assertEqual(verify.returncode, 0, verify.stderr)

    def test_the_ml_dsa_key_comes_from_the_environment(self) -> None:
        keys = self.keys(required=True)
        env = {**self.env, "CMUX_PQ_SIGNING_KEY": self.pq.read_text()}
        result, out = self.sign(keys, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.pq_id, out.read_text())
        self.assertNotIn("PRIVATE KEY", result.stderr + result.stdout)

    def test_a_required_partner_without_its_key_signs_nothing(self) -> None:
        result, out = self.sign(self.keys(required=True))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ML-DSA-87", result.stderr)
        self.assertFalse(out.exists())

    def test_a_named_partner_that_is_not_yet_required_still_needs_its_key(self) -> None:
        # One key signs several kinds of file; a reader whose ratchet armed refuses its classical-only files.
        result, out = self.sign(self.keys(required=False))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ratchet", result.stderr)
        self.assertFalse(out.exists())

    def test_verify_refuses_a_stripped_file_when_the_partner_is_required(self) -> None:
        result, out = self.sign(self.keys(required=None))
        self.assertEqual(result.returncode, 0, result.stderr)
        verify = self.script("verify", "--pointer", str(out), "--keys", str(self.keys(required=True)))
        self.assertNotEqual(verify.returncode, 0)
        self.assertIn("ML-DSA-87", verify.stderr)

    def test_verify_refuses_a_bad_ml_dsa_signature(self) -> None:
        keys = self.keys(required=False)
        result, out = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        envelope = json.loads(out.read_text())
        for entry in envelope["signatures"]:
            if entry["key_id"] == self.pq_id:
                sig = bytearray(base64.b64decode(entry["sig"]))
                sig[10] ^= 1
                entry["sig"] = base64.b64encode(bytes(sig)).decode()
        out.write_text(json.dumps(envelope))
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys))
        self.assertNotEqual(verify.returncode, 0)
        self.assertIn("does not check", verify.stderr)

    def test_an_ml_dsa_key_the_keys_file_does_not_name_is_skipped(self) -> None:
        result, out = self.sign(self.keys(required=None), "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("skipped", result.stderr)
        self.assertNotIn(self.pq_id, out.read_text())

    def test_a_classical_keys_file_still_signs_and_verifies_as_before(self) -> None:
        keys = self.keys(required=None)
        result, out = self.sign(keys)
        self.assertEqual(result.returncode, 0, result.stderr)
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys))
        self.assertEqual(verify.returncode, 0, verify.stderr)

    def test_newer_still_orders_against_a_classical_published_file(self) -> None:
        # The published file predates the partner; once the partner is required it must still be compared.
        old_payload = {"schema": 1, "channel": "every-merge", "key": "a" * 64, "archive": f"web-bundles-{'b' * 64}.tar.gz",
                       "sha256": "b" * 64, "size": 42, "outputs": "c" * 64, "abi": 2, "commit": "2" * 40,
                       "committed_at": 1_760_000_100, "published_at": 1_760_000_160}
        self.payload.write_text(json.dumps(old_payload))
        result, published = self.sign(self.keys(required=None))
        self.assertEqual(result.returncode, 0, result.stderr)
        current = self.tmp / "current.json"
        published.rename(current)
        older = {**old_payload, "commit": "1" * 40, "committed_at": 1_760_000_000, "published_at": 1_760_000_060}
        self.payload.write_text(json.dumps(older))
        keys = self.keys(required=True)
        result, new = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        newer = self.script("newer", "--pointer", str(new), "--keys", str(keys), "--current", str(current))
        self.assertNotEqual(newer.returncode, 0, newer.stderr)
        self.assertNotIn("replacing the published pointer", newer.stderr)

    def test_an_extra_keys_partner_signs_too(self) -> None:
        extra = self.tmp / "ed2.pem"
        extra_pq = self.tmp / "pq2.pem"
        self.run_openssl("genpkey", "-algorithm", "ed25519", "-out", str(extra))
        self.run_openssl("genpkey", "-algorithm", "ML-DSA-87", "-out", str(extra_pq))
        ed2 = self.run_openssl("pkey", "-in", str(extra), "-pubout", "-outform", "DER")[len(ED25519_SPKI_PREFIX):]
        pq2 = self.run_openssl("pkey", "-in", str(extra_pq), "-pubout", "-outform", "DER")[-2592:]
        ed2_id, pq2_id = hashlib.sha256(ed2).hexdigest()[:16], hashlib.sha256(pq2).hexdigest()[:16]
        keys = json.loads(self.keys(required=True).read_text())
        keys["keys"].append({"id": ed2_id, "ed25519": base64.b64encode(ed2).decode(),
                             "ml_dsa_87": {"id": pq2_id, "key": base64.b64encode(pq2).decode(), "required": True}})
        path = self.tmp / "keys-two.json"
        path.write_text(json.dumps(keys))
        result, out = self.sign(path, "--extra-key", str(extra), "--pq-key", str(self.pq), "--pq-key", str(extra_pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        ids = {s["key_id"] for s in json.loads(out.read_text())["signatures"]}
        self.assertEqual(ids, {self.ed_id, self.pq_id, ed2_id, pq2_id})
        # Without the extra key's partner key, nothing is signed.
        result, out = self.sign(path, "--extra-key", str(extra), "--pq-key", str(self.pq))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(pq2_id, result.stderr)

    def test_an_ml_dsa_entry_without_its_alg_is_refused(self) -> None:
        keys = self.keys(required=False)
        result, out = self.sign(keys, "--pq-key", str(self.pq))
        envelope = json.loads(out.read_text())
        for entry in envelope["signatures"]:
            entry.pop("alg", None)
        out.write_text(json.dumps(envelope))
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys))
        self.assertNotEqual(verify.returncode, 0)


if __name__ == "__main__":
    unittest.main()
