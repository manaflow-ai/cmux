#!/usr/bin/env python3
"""scripts/cmux-next/web-ota-pointer.py signs every envelope with ed25519 and, when the keys file names an
ML-DSA-87 partner, with ML-DSA-87 too (cmux-tui/crates/cmux-signed-envelope/src/hybrid.rs reads both).

A signer must never publish a file its readers refuse: a keys file whose partner is `required` makes `sign`
fail without the ML-DSA-87 key, and `verify` holds a file to the same rules as the Rust reader (a present
ML-DSA-87 signature must check; a required one must be present). Needs OpenSSL 3.5 or newer (ML-DSA).
"""

from __future__ import annotations

import base64
from concurrent.futures import ThreadPoolExecutor
import functools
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
        out = subprocess.run([path, "version"], capture_output=True, text=True, timeout=60).stdout
        match = re.match(r"OpenSSL (\d+)\.(\d+)", out)
        if match and (int(match.group(1)), int(match.group(2))) >= (3, 5):
            return path
    return None


def _usable_cpus() -> int:
    try:
        return len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        return os.cpu_count() or 1


def _parallel_case(fn):
    @functools.wraps(fn)
    def wrapper(self):
        if getattr(self, "_running_in_pool", False):
            return fn(self)
        exc = self._case_results[fn.__name__]
        if exc is not None:
            raise exc

    wrapper._is_parallel_case = True
    return wrapper


class HybridSignTest(unittest.TestCase):
    @classmethod
    def _gen_keypair(cls, tag: str) -> tuple[Path, Path, str, bytes, str, bytes]:
        ed = cls._key_dir / f"ed-{tag}.pem"
        pq = cls._key_dir / f"pq-{tag}.pem"
        subprocess.run([cls._openssl, "genpkey", "-algorithm", "ed25519", "-out", str(ed)],
                       check=True, capture_output=True, timeout=60)
        subprocess.run([cls._openssl, "genpkey", "-algorithm", "ML-DSA-87", "-out", str(pq)],
                       check=True, capture_output=True, timeout=60)
        ed_raw = subprocess.run([cls._openssl, "pkey", "-in", str(ed), "-pubout", "-outform", "DER"],
                                check=True, capture_output=True, timeout=60).stdout[len(ED25519_SPKI_PREFIX):]
        pq_raw = subprocess.run([cls._openssl, "pkey", "-in", str(pq), "-pubout", "-outform", "DER"],
                                check=True, capture_output=True, timeout=60).stdout[-2592:]
        return (ed, pq, hashlib.sha256(ed_raw).hexdigest()[:16], ed_raw,
                hashlib.sha256(pq_raw).hexdigest()[:16], pq_raw)

    @classmethod
    def setUpClass(cls) -> None:
        cls._openssl = openssl_with_ml_dsa()
        if cls._openssl is None:
            raise unittest.SkipTest("no OpenSSL 3.5+ openssl on this machine")
        cls._key_dir = Path(tempfile.mkdtemp(prefix="web-ota-keys-"))
        cls.addClassCleanup(shutil.rmtree, cls._key_dir, True)
        with ThreadPoolExecutor(max_workers=2) as pool:
            f_primary = pool.submit(cls._gen_keypair, "primary")
            f_extra = pool.submit(cls._gen_keypair, "extra")
            cls._primary = f_primary.result()
            cls._extra = f_extra.result()
        case_names = sorted(
            name for name, val in cls.__dict__.items()
            if getattr(val, "_is_parallel_case", False)
        )

        def run_one(name: str) -> tuple[str, BaseException | None]:
            inst = cls(methodName=name)
            inst._running_in_pool = True
            try:
                inst.setUp()
                try:
                    getattr(inst, name)()
                finally:
                    inst.tearDown()
                    inst.doCleanups()
                return name, None
            except BaseException as exc:
                return name, exc

        workers = min(_usable_cpus(), len(case_names), 8)
        with ThreadPoolExecutor(max_workers=workers) as pool:
            cls._case_results = dict(pool.map(run_one, case_names))

    def setUp(self) -> None:
        if not getattr(self, "_running_in_pool", False):
            return
        self.openssl = self._openssl
        self.tmp = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.ed, self.pq, self.ed_id, self.ed_raw, self.pq_id, self.pq_raw = self._primary
        self.payload = self.tmp / "payload.json"
        self.payload.write_text(json.dumps({"schema": 1, "purpose": "cmux-test"}))
        self.env = {**os.environ, "CMUX_OPENSSL": self.openssl}
        self.env.pop("CMUX_PQ_SIGNING_KEY", None)

    def run_openssl(self, *argv: str) -> bytes:
        return subprocess.run([self.openssl, *argv], check=True, capture_output=True, timeout=60).stdout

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
                              env=env or self.env, timeout=60)

    def sign(self, keys: Path, *extra: str, env: dict | None = None) -> tuple[subprocess.CompletedProcess, Path]:
        out = self.tmp / "out.json"
        out.unlink(missing_ok=True)
        result = self.script("sign", "--payload", str(self.payload), "--key", str(self.ed), "--keys", str(keys),
                             "--out", str(out), *extra, env=env)
        return result, out

    @_parallel_case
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

    @_parallel_case
    def test_the_ml_dsa_key_comes_from_the_environment(self) -> None:
        keys = self.keys(required=True)
        env = {**self.env, "CMUX_PQ_SIGNING_KEY": self.pq.read_text()}
        result, out = self.sign(keys, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(self.pq_id, out.read_text())
        self.assertNotIn("PRIVATE KEY", result.stderr + result.stdout)

    @_parallel_case
    def test_a_required_partner_without_its_key_signs_nothing(self) -> None:
        result, out = self.sign(self.keys(required=True))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ML-DSA-87", result.stderr)
        self.assertFalse(out.exists())

    @_parallel_case
    def test_a_named_partner_that_is_not_yet_required_still_needs_its_key(self) -> None:
        # One key signs several kinds of file; a reader whose ratchet armed refuses its classical-only files.
        result, out = self.sign(self.keys(required=False))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("ratchet", result.stderr)
        self.assertFalse(out.exists())

    @_parallel_case
    def test_verify_refuses_a_stripped_file_when_the_partner_is_required(self) -> None:
        result, out = self.sign(self.keys(required=None))
        self.assertEqual(result.returncode, 0, result.stderr)
        verify = self.script("verify", "--pointer", str(out), "--keys", str(self.keys(required=True)))
        self.assertNotEqual(verify.returncode, 0)
        self.assertIn("ML-DSA-87", verify.stderr)

    @_parallel_case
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

    @_parallel_case
    def test_an_ml_dsa_key_the_keys_file_does_not_name_is_skipped(self) -> None:
        result, out = self.sign(self.keys(required=None), "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("skipped", result.stderr)
        self.assertNotIn(self.pq_id, out.read_text())

    @_parallel_case
    def test_a_classical_keys_file_still_signs_and_verifies_as_before(self) -> None:
        keys = self.keys(required=None)
        result, out = self.sign(keys)
        self.assertEqual(result.returncode, 0, result.stderr)
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys))
        self.assertEqual(verify.returncode, 0, verify.stderr)

    @_parallel_case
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

    @_parallel_case
    def test_an_extra_keys_partner_signs_too(self) -> None:
        extra, extra_pq, ed2_id, ed2, pq2_id, pq2 = self._extra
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

    @_parallel_case
    def test_an_ml_dsa_entry_without_its_alg_is_refused(self) -> None:
        keys = self.keys(required=False)
        result, out = self.sign(keys, "--pq-key", str(self.pq))
        envelope = json.loads(out.read_text())
        for entry in envelope["signatures"]:
            entry.pop("alg", None)
        out.write_text(json.dumps(envelope))
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys))
        self.assertNotEqual(verify.returncode, 0)

    def _make_keypair(self, tag: str) -> tuple[Path, Path, str, bytes, str, bytes]:
        return self._extra

    @_parallel_case
    def test_cross_key_classical_downgrade_refused_when_any_key_requires_pq(self) -> None:
        ed2, _, ed2_id, ed2_raw, _, _ = self._make_keypair("s2")
        keys_path = self.tmp / "keys-mixed.json"
        keys_path.write_text(json.dumps({"keys": [
            {"id": self.ed_id, "ed25519": base64.b64encode(self.ed_raw).decode(),
             "ml_dsa_87": {"id": self.pq_id, "key": base64.b64encode(self.pq_raw).decode(), "required": True}},
            {"id": ed2_id, "ed25519": base64.b64encode(ed2_raw).decode()},
        ]}))
        ed2_only = self.tmp / "keys-ed2.json"
        ed2_only.write_text(json.dumps({"keys": [{"id": ed2_id, "ed25519": base64.b64encode(ed2_raw).decode()}]}))
        out = self.tmp / "ed2-classical.json"
        res = self.script("sign", "--payload", str(self.payload), "--key", str(ed2), "--keys", str(ed2_only),
                          "--out", str(out))
        self.assertEqual(res.returncode, 0, res.stderr)
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys_path))
        self.assertNotEqual(verify.returncode, 0, "classical-only sibling key must be refused when keyring requires PQ")

    @_parallel_case
    def test_bad_ml_dsa_signature_never_falls_through_to_second_key(self) -> None:
        ed2, _, ed2_id, ed2_raw, _, _ = self._make_keypair("ft")
        keys_path = self.tmp / "keys-ft.json"
        keys_path.write_text(json.dumps({"keys": [
            {"id": self.ed_id, "ed25519": base64.b64encode(self.ed_raw).decode(),
             "ml_dsa_87": {"id": self.pq_id, "key": base64.b64encode(self.pq_raw).decode(), "required": False}},
            {"id": ed2_id, "ed25519": base64.b64encode(ed2_raw).decode()},
        ]}))
        result, out = self.sign(keys_path, "--extra-key", str(ed2), "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        envelope = json.loads(out.read_text())
        for entry in envelope["signatures"]:
            if entry["key_id"] == self.pq_id:
                sig = bytearray(base64.b64decode(entry["sig"]))
                sig[7] ^= 1
                entry["sig"] = base64.b64encode(bytes(sig)).decode()
        out.write_text(json.dumps(envelope))
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys_path))
        self.assertNotEqual(verify.returncode, 0, "bad PQ signature must not fall through to sibling classical key")
        # Also when the tampered PQ partner's paired classical key is absent.
        envelope["signatures"] = [s for s in envelope["signatures"] if s["key_id"] != self.ed_id]
        out.write_text(json.dumps(envelope))
        verify2 = self.script("verify", "--pointer", str(out), "--keys", str(keys_path))
        self.assertNotEqual(verify2.returncode, 0, "bad PQ signature must fail closed even without its paired Ed25519 entry")

    @_parallel_case
    def test_encoding_duplicate_keys_alg_and_signature_count_checks(self) -> None:
        keys = self.keys(required=None)
        result, out = self.sign(keys)
        self.assertEqual(result.returncode, 0, result.stderr)
        envelope = json.loads(out.read_text())
        # Non-null alg on an Ed25519 entry must be refused.
        bad_alg = json.loads(json.dumps(envelope))
        bad_alg["signatures"][0]["alg"] = "ed25519-bogus"
        p = self.tmp / "bad-alg.json"
        p.write_text(json.dumps(bad_alg))
        self.assertNotEqual(self.script("verify", "--pointer", str(p), "--keys", str(keys)).returncode, 0)
        # Duplicate key_id in signatures must be refused.
        dup_id = json.loads(json.dumps(envelope))
        dup_id["signatures"].append(dict(dup_id["signatures"][0]))
        p = self.tmp / "dup-id.json"
        p.write_text(json.dumps(dup_id))
        self.assertNotEqual(self.script("verify", "--pointer", str(p), "--keys", str(keys)).returncode, 0)
        # Duplicate JSON key in envelope must be refused.
        raw_dup = '{"schema":1,"payload":"' + envelope["payload"] + '","payload":"' + envelope["payload"] + '","signatures":' + json.dumps(envelope["signatures"]) + '}'
        p = self.tmp / "dup-json.json"
        p.write_text(raw_dup)
        self.assertNotEqual(self.script("verify", "--pointer", str(p), "--keys", str(keys)).returncode, 0)
        # Excess signature count must be refused.
        flood = json.loads(json.dumps(envelope))
        flood["signatures"] = [{"key_id": f"{i:016x}", "sig": "AAAA"} for i in range(40)] + flood["signatures"]
        p = self.tmp / "flood.json"
        p.write_text(json.dumps(flood))
        self.assertNotEqual(self.script("verify", "--pointer", str(p), "--keys", str(keys)).returncode, 0)
        # Non-canonical base64 (non-zero trailing pad bits) on keys/payload must be refused.
        bad_b64 = json.loads(json.dumps(envelope))
        # "e30=" is "{}" (valid); "e31=" has non-zero unused bits and decodes to b"{}" without canonical check.
        bad_b64["payload"] = "e31="
        p = self.tmp / "noncanon.json"
        p.write_text(json.dumps(bad_b64))
        self.assertNotEqual(self.script("verify", "--pointer", str(p), "--keys", str(keys)).returncode, 0)

    @_parallel_case
    def test_multi_slot_ml_dsa_partners_and_concatenated_env_pem(self) -> None:
        _, pq2, _, _, pq2_id, pq2_raw = self._make_keypair("slot2")
        keys_path = self.tmp / "keys-multislot.json"
        keys_path.write_text(json.dumps({"keys": [{
            "id": self.ed_id,
            "ed25519": base64.b64encode(self.ed_raw).decode(),
            "ml_dsa_87": [
                {"id": self.pq_id, "key": base64.b64encode(self.pq_raw).decode(), "required": True},
                {"id": pq2_id, "key": base64.b64encode(pq2_raw).decode(), "required": True},
            ],
        }]}))
        env = {**self.env, "CMUX_PQ_SIGNING_KEY": self.pq.read_text() + "\n" + pq2.read_text()}
        result, out = self.sign(keys_path, env=env)
        self.assertEqual(result.returncode, 0, result.stderr)
        sigs = json.loads(out.read_text())["signatures"]
        self.assertEqual({s["key_id"] for s in sigs}, {self.ed_id, self.pq_id, pq2_id})
        verify = self.script("verify", "--pointer", str(out), "--keys", str(keys_path))
        self.assertEqual(verify.returncode, 0, verify.stderr)
        # Verifying with only the second slot present must also succeed.
        one_slot = json.loads(out.read_text())
        one_slot["signatures"] = [s for s in one_slot["signatures"] if s["key_id"] != self.pq_id]
        out.write_text(json.dumps(one_slot))
        verify2 = self.script("verify", "--pointer", str(out), "--keys", str(keys_path))
        self.assertEqual(verify2.returncode, 0, verify2.stderr)

    @_parallel_case
    def test_newer_upgrades_classical_current_to_hybrid_and_rejects_tampered_pq_current(self) -> None:
        p = {"schema": 1, "channel": "every-merge", "key": "a" * 64, "archive": f"web-bundles-{'b' * 64}.tar.gz",
             "sha256": "b" * 64, "size": 42, "outputs": "c" * 64, "abi": 2, "commit": "2" * 40,
             "committed_at": 1_760_000_100, "published_at": 1_760_000_160}
        self.payload.write_text(json.dumps(p))
        result, classical = self.sign(self.keys(required=None))
        self.assertEqual(result.returncode, 0, result.stderr)
        current = self.tmp / "current-classical.json"
        classical.rename(current)
        keys = self.keys(required=True)
        result, hybrid_new = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        # Same build/key, but current lacks the configured ML-DSA-87 signature while new carries it: must publish (0)!
        upgrade = self.script("newer", "--pointer", str(hybrid_new), "--keys", str(keys), "--current", str(current))
        self.assertEqual(upgrade.returncode, 0, f"expected 0 to upgrade classical current to hybrid: {upgrade.stderr}")
        # Current with a TAMPERED PQ signature (newer committed_at than new) must be rejected and replaced (0).
        newer_p = {**p, "commit": "3" * 40, "key": "d" * 64, "committed_at": 1_760_000_999}
        self.payload.write_text(json.dumps(newer_p))
        result, bad_cur = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(result.returncode, 0, result.stderr)
        env_doc = json.loads(bad_cur.read_text())
        for s in env_doc["signatures"]:
            if s["key_id"] == self.pq_id:
                raw = bytearray(base64.b64decode(s["sig"]))
                raw[5] ^= 1
                s["sig"] = base64.b64encode(bytes(raw)).decode()
        tampered = self.tmp / "tampered-current.json"
        tampered.write_text(json.dumps(env_doc))
        replace = self.script("newer", "--pointer", str(hybrid_new), "--keys", str(keys), "--current", str(tampered))
        self.assertEqual(replace.returncode, 0, replace.stderr)
        self.assertIn("replacing the published pointer", replace.stderr)

    @_parallel_case
    def test_config_ring_keys_verifies_published_seq(self) -> None:
        ring_script = ROOT / "scripts/ci/cmux-config-ring.py"
        src = self.tmp / "ring-source.json"
        src.write_text(json.dumps({"flags": {"chat.fast-send": False}}))
        p7 = self.tmp / "ring-p7.json"
        p6 = self.tmp / "ring-p6.json"
        for seq, dst in ((7, p7), (6, p6)):
            r = subprocess.run([sys.executable, str(ring_script), "payload", "--source", str(src),
                                "--ring", "feat-cmux-next", "--seq", str(seq), "--now", "1000", "--out", str(dst)],
                               capture_output=True, text=True, timeout=60)
            self.assertEqual(r.returncode, 0, r.stderr)
        keys = self.keys(required=True)
        signed = self.tmp / "ring-signed.json"
        res = self.script("sign", "--payload", str(p7), "--key", str(self.ed), "--pq-key", str(self.pq),
                          "--keys", str(keys), "--out", str(signed))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertLessEqual(signed.stat().st_size, 64 * 1024)
        forged = self.tmp / "ring-forged.json"
        forged_body = json.dumps({"purpose": "cmux-config-ring", "seq": 999_999_999_999}).encode()
        forged.write_text(json.dumps({"schema": 1, "payload": base64.b64encode(forged_body).decode(), "signatures": []}))
        # With --keys: an unsigned or forged high-seq file is ignored (0) instead of blocking publishes.
        r_seq = subprocess.run([sys.executable, str(ring_script), "seq", "--published", str(forged), "--keys", str(keys)],
                               capture_output=True, text=True, timeout=60)
        self.assertEqual(r_seq.returncode, 0, r_seq.stderr)
        self.assertEqual(r_seq.stdout.strip(), "0")
        r_new = subprocess.run([sys.executable, str(ring_script), "newer", "--published", str(forged),
                                "--payload", str(p7), "--keys", str(keys)], capture_output=True, text=True, timeout=60)
        self.assertEqual(r_new.returncode, 0, r_new.stderr)
        # A legitimately signed higher-seq file still blocks a lower seq.
        r_old = subprocess.run([sys.executable, str(ring_script), "newer", "--published", str(signed),
                                "--payload", str(p6), "--keys", str(keys)], capture_output=True, text=True, timeout=60)
        self.assertEqual(r_old.returncode, 3, r_old.stdout + r_old.stderr)

    @_parallel_case
    def test_machine_update_same_build_upgrade_verifies_per_binary_sha256(self) -> None:
        base = {
            "schema": 1,
            "purpose": "cmux-cloud-machine-update",
            "channel": "feat-cmux-next",
            "commit": "2" * 40,
            "committed_at": 1_760_000_100,
            "published_at": 1_760_000_160,
            "expires_at": 1_900_000_000,
            "targets": {
                "x86_64-unknown-linux-musl": {
                    "cmux-tui": {
                        "url": f"https://files.cmux.com/cmux-tui/{'2' * 40}/cmux-tui-x86_64-unknown-linux-musl",
                        "sha256": "a" * 64,
                        "size": 100,
                    },
                    "cmux-tui-hook": {
                        "url": f"https://files.cmux.com/cmux-tui/{'2' * 40}/cmux-tui-hook-x86_64-unknown-linux-musl",
                        "sha256": "b" * 64,
                        "size": 50,
                    },
                },
            },
        }
        self.payload.write_text(json.dumps(base))
        res, classical = self.sign(self.keys(required=None))
        self.assertEqual(res.returncode, 0, res.stderr)
        current = self.tmp / "machine-cur.json"
        classical.rename(current)
        keys = self.keys(required=True)
        # Matching per-binary sha256s: hybrid upgrade of same commit is allowed (0).
        res, hybrid_same = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(res.returncode, 0, res.stderr)
        upgrade = self.script("newer", "--pointer", str(hybrid_same), "--keys", str(keys), "--current", str(current))
        self.assertEqual(upgrade.returncode, 0, upgrade.stderr)
        # Altered binary sha256 inside the existing target: same_build_upgrade must refuse (3).
        mutated = json.loads(json.dumps(base))
        mutated["targets"]["x86_64-unknown-linux-musl"]["cmux-tui"]["sha256"] = "f" * 64
        self.payload.write_text(json.dumps(mutated))
        res, hybrid_mut = self.sign(keys, "--pq-key", str(self.pq))
        self.assertEqual(res.returncode, 0, res.stderr)
        refused = self.script("newer", "--pointer", str(hybrid_mut), "--keys", str(keys), "--current", str(current))
        self.assertEqual(refused.returncode, 3, f"expected 3 when target binary sha256 changed: {refused.stderr}")


class WorkflowPqSecretWiringTest(unittest.TestCase):
    def test_reusable_workflows_using_pq_signing_key_declare_and_receive_it(self) -> None:
        workflows_dir = ROOT / ".github" / "workflows"
        for wf in sorted(workflows_dir.glob("*.yml")):
            text = wf.read_text(encoding="utf-8")
            if "secrets.CMUX_WEB_OTA_PQ_SIGNING_KEY" not in text:
                continue
            if "workflow_call:" not in text:
                continue
            header = text.split("\njobs:", 1)[0]
            if "CMUX_WEB_OTA_SIGNING_KEY:" not in header:
                continue
            self.assertIn(
                "CMUX_WEB_OTA_PQ_SIGNING_KEY:",
                header,
                f"{wf.name} declares CMUX_WEB_OTA_SIGNING_KEY in workflow_call.secrets but omits CMUX_WEB_OTA_PQ_SIGNING_KEY",
            )
            rel = f"./.github/workflows/{wf.name}"
            for caller in sorted(workflows_dir.glob("*.yml")):
                caller_text = caller.read_text(encoding="utf-8")
                if rel not in caller_text:
                    continue
                for block in caller_text.split(rel)[1:]:
                    # Bound to this caller job block (until the next top-level job under `  <id>:`).
                    job_tail = re.split(r"\n  [A-Za-z0-9_-]+:\n", block, maxsplit=1)[0]
                    if "CMUX_WEB_OTA_SIGNING_KEY:" in job_tail:
                        self.assertIn(
                            "CMUX_WEB_OTA_PQ_SIGNING_KEY:",
                            job_tail,
                            f"{caller.name} calls {wf.name} with CMUX_WEB_OTA_SIGNING_KEY without forwarding CMUX_WEB_OTA_PQ_SIGNING_KEY",
                        )


if __name__ == "__main__":
    unittest.main()
