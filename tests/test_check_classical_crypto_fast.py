#!/usr/bin/env python3
"""Unit tests for cmux/scripts/ci/check_classical_crypto.py optimizations and parity."""
from __future__ import annotations

import importlib.util
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "scripts/ci/check_classical_crypto.py"
SPEC = importlib.util.spec_from_file_location("check_classical_crypto_fast", SCRIPT)
assert SPEC and SPEC.loader
ccc = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = ccc
SPEC.loader.exec_module(ccc)


def _git_repo(test: unittest.TestCase, files: dict[str, bytes]) -> Path:
    root = Path(tempfile.mkdtemp())
    test.addCleanup(shutil.rmtree, root, True)
    for rel, content in files.items():
        target = root / rel
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(content)
    git_env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "init", "-q", str(root)], check=True, timeout=30, env=git_env)
    subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "add", "-A"], check=True, timeout=30, env=git_env)
    return root


class ClassicalCryptoFastTest(unittest.TestCase):
    def setUp(self) -> None:
        env_p = mock.patch.dict(os.environ, {"GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"})
        env_p.start()
        self.addCleanup(env_p.stop)

    def test_every_pattern_branch_is_covered_by_fast_tokens(self) -> None:
        samples = [
            "Curve25519.Signing", "ring::signature::ED25519", "ED25519", "ed25519_dalek",
            "Ed25519PrivateKey", "Ed25519PublicKey", "Ed25519KeyPair", '"Ed25519"', "'EdDSA'",
            "-algorithm ed25519", "crypto/ed25519", 'generateKeyPair("ed25519")', 'generateKeyPairSync("ed25519")',
            "ssh-keygen -t ed25519",
            "P256.Signing", "P384.Signing", "P521.Signing", "ECDSA_P256", "ECDSA_P384", "ECDSA_P521",
            "p256::ecdsa", "p384::ecdsa", "p521::ecdsa", '"ES256"', '"ES384"', '"ES512"',
            'namedCurve: "P-256"', 'namedCurve: "P-384"', 'namedCurve: "P-521"',
            "kSecAttrKeyTypeECSECPrimeRandom", "SECP256R1", "secp384r1", "prime256v1",
            "ecdsa.Sign", "elliptic.P256", "elliptic.P384", "elliptic.P521",
            "SecKeyCreateSignature", "SecKeyVerifySignature", "ecdsaSignatureMessageX962", "crypto/ecdsa",
            'generateKeyPair("ec")', "ssh-keygen -t ecdsa", "openssl ecparam",
            "Curve25519.KeyAgreement", "x25519_dalek", '"X25519"', "X25519PrivateKey", "X25519PublicKey",
            "crypto/ecdh", "ecdh.X25519", "-algorithm X25519", 'generateKeyPair("x25519")',
            "P256.KeyAgreement", "P384.KeyAgreement", "P521.KeyAgreement",
            "p256::ecdh", "p384::ecdh", "p521::ecdh", '"ECDH"', "ring::agreement", "-algorithm EC", "ecdhKeyExchange",
            "snow::Builder", "hpke::Kem", "boringtun", "Noise_IK_25519",
            "RSASSA-PKCS1", "RSA-PSS", "RSA-OAEP", '"RS256"', '"RS384"', '"RS512"', '"PS256"', '"PS384"', '"PS512"',
            "rsa::RsaPrivateKey", "RsaPrivateKey", "-algorithm RSA",
            "ring::signature::RSA_PKCS1", "ring::signature::RSA_PSS", "rsaSignatureMessage",
            "kSecAttrKeyTypeRSA", "crypto/rsa", 'generateKeyPair("rsa")', "ssh-keygen -t rsa", "openssl genrsa",
        ]
        for sample in samples:
            self.assertIsNotNone(ccc.COMPILED.search(sample), f"COMPILED missed {sample!r}")
            self.assertIsNotNone(
                ccc._FAST_TOKENS_BYTES_RE.search(sample.encode("utf-8")),
                f"FAST_TOKENS missed {sample!r}",
            )

    def test_adversarial_edge_cases_and_fork_pool_parity(self) -> None:
        files: dict[str, bytes] = {
            "bin.rs": b"let raw = b\x00; use ring::signature::ED25519;\n",
            "conv.ts": b"export const conversation = 'universal rehearsal CONVERSATION';\n",
            "utf8.swift": b"// caf\xc3\xa9 \xf0\x9f\x94\x92\nlet k = Curve25519.Signing.PrivateKey()\n",
            "word_boundary.rs": b"let myED25519var = 1;\n",
            "case_sensitive.ts": b'const alg = "eddsa";\n',
            "gone.rs": b"use ring::signature::ED25519;\n",
            "target.rs": b"use ring::signature::ED25519;\n",
        }
        # >= 70 candidate files to trigger the round-robin fork pool (>= 64).
        for idx in range(70):
            files[f"mod/f{idx:03d}.rs"] = (
                f"use x25519_dalek::PublicKey; // {idx}\n".encode("utf-8")
                if idx % 2 == 0
                else f"// mentions 25519 in prose only {idx}\n".encode("utf-8")
            )
        root = _git_repo(self, files)
        # Symlink to a matching file and symlink to a directory named like a source file must both be skipped.
        os.symlink(root / "target.rs", root / "link.rs")
        ext_dir = root / "ext_dir"
        ext_dir.mkdir()
        (ext_dir / "nested.rs").write_text("use ring::signature::ED25519;\n", encoding="utf-8")
        os.symlink(ext_dir, root / "dirlink.rs")
        subprocess.run(["git", "-c", "core.hooksPath=/dev/null", "-C", str(root), "add", "link.rs", "dirlink.rs"], check=True, timeout=30)
        (root / "gone.rs").unlink()

        par = ccc.counts(root)
        orig_cpus = ccc._usable_cpus
        try:
            ccc._usable_cpus = lambda: 1
            ser = ccc.counts(root)
        finally:
            ccc._usable_cpus = orig_cpus

        self.assertEqual(par, ser)
        self.assertEqual(par["bin.rs"], 1)
        self.assertEqual(par["utf8.swift"], 1)
        self.assertEqual(par["target.rs"], 1)
        self.assertNotIn("conv.ts", par)
        self.assertNotIn("word_boundary.rs", par)
        self.assertNotIn("case_sensitive.ts", par)
        self.assertNotIn("gone.rs", par)
        self.assertNotIn("link.rs", par)
        self.assertNotIn("dirlink.rs", par)
        self.assertEqual(len([k for k in par if k.startswith("mod/")]), 35)

    def test_empty_non_source_repo(self) -> None:
        root = _git_repo(self, {"README.md": b"ED25519\n"})
        self.assertEqual(ccc.counts(root), {})


if __name__ == "__main__":
    unittest.main()
