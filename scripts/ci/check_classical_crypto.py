#!/usr/bin/env python3
"""No new classical-only signature or key exchange.

Post-quantum migration (NSA CNSA 2.0; NIST FIPS 203/204/205, SP 800-208; NIST IR 8547): every place cmux
signs, verifies or agrees a key moves to ML-DSA-87 / ML-KEM-1024, hybrid with a classical algorithm where
old readers must keep working (cmux-tui/crates/cmux-signed-envelope/src/hybrid.rs is the pattern). A
classical-only use (Ed25519, ECDSA P-256, X25519, ECDH, EdDSA/ES256 JWTs, Noise and HPKE over X25519...)
that is not yet migrated stays only on the allowlist, each file with its count, a reason and a deadline.

The check counts the patterns per tracked source file and compares with
scripts/ci/classical-crypto-allowlist.json:

- a file over its count, or a new file with a match, fails (pull requests);
- an entry past its deadline is a warning on pull requests and fails with --deadlines (the weekly
  pq-crypto-watch workflow), so a missed migration date turns that job red instead of passing quietly;
- --update writes lower counts and drops files that no longer match (it never raises a count or adds a
  file: a new use is a decision, so its entry is written by hand with its reason and deadline).

A file that also uses ML-DSA or ML-KEM (a hybrid) still counts: its classical half is listed with the
reason "hybrid". Tests, fixtures, docs, vendored and generated code are exempt.
"""
from __future__ import annotations

import datetime as dt
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
ALLOWLIST = ROOT / "scripts/ci/classical-crypto-allowlist.json"
SOURCE = re.compile(r"\.(rs|swift|ts|tsx|js|mjs|cjs|py|go|sh|kt|java|c|cc|cpp|m|mm|h)$")
EXEMPT = re.compile(
    r"(^|/)(tests?|Tests|fixtures?|testdata|test-support|evals?|examples|benches|vendor|node_modules|third_party"
    r"|generated|Generated|ghostty|ghostty-next|homebrew-cmux|Prototypes|experiments|capture-scratch)/"
    r"|_tests?\.(rs|py|go|ts)$|(^|/)tests\.rs$|(^|/)test_[^/]*\.py$|\.(test|spec)\.(ts|tsx|js|mjs)$"
    r"|Tests?\.swift$|(^|/)scripts/ci/check_classical_crypto\.py$"
)
# One alternation per algorithm family; the count is the number of matches in a file.
PATTERNS = {
    "ed25519": r"Curve25519\.Signing|ring::signature::ED25519|\bED25519\b|ed25519_dalek|Ed25519(Private|Public)Key"
               r"|Ed25519KeyPair|[\"']Ed25519[\"']|[\"']EdDSA[\"']|-algorithm\s+ed25519|crypto/ed25519"
               r"|generateKeyPair(?:Sync)?\(\s*[\"']ed25519[\"']|ssh-keygen\b[^#\n]*-t\s+ed25519\b",
    "ecdsa": r"P(256|384|521)\.Signing|ECDSA_P(256|384|521)|p(256|384|521)::ecdsa|[\"']ES(256|384|512)[\"']"
             r"|namedCurve:\s*[\"']P-(256|384|521)[\"']|kSecAttrKeyTypeECSECPrimeRandom"
             r"|SECP(256|384|521)R1|secp(256|384|521)r1|prime256v1|ecdsa\.Sign|elliptic\.P(256|384|521)"
             r"|SecKey(?:Create|Verify)Signature|ecdsaSignatureMessageX962|crypto/ecdsa"
             r"|generateKeyPair(?:Sync)?\(\s*[\"']ec[\"']|ssh-keygen\b[^#\n]*-t\s+ecdsa\b|openssl\s+ecparam\b",
    "x25519": r"Curve25519\.KeyAgreement|x25519_dalek|[\"']X25519[\"']|X25519(?:Private|Public)Key"
              r"|crypto/ecdh|ecdh\.X25519|-algorithm\s+X25519\b|generateKeyPair(?:Sync)?\(\s*[\"']x25519[\"']",
    "ecdh": r"P(256|384|521)\.KeyAgreement|p(256|384|521)::ecdh|[\"']ECDH[\"']|ring::agreement|-algorithm\s+EC\b"
            r"|ecdhKeyExchange",
    "noise-hpke": r"\bsnow::|\bhpke::|boringtun|Noise_\w+_25519",
    "rsa": r"RSASSA-PKCS1|RSA-PSS|RSA-OAEP|[\"'](RS|PS)(256|384|512)[\"']|rsa::|RsaPrivateKey|-algorithm\s+RSA\b"
           r"|ring::signature::RSA_(?:PKCS1|PSS)|rsaSignatureMessage|kSecAttrKeyTypeRSA|crypto/rsa"
           r"|generateKeyPair(?:Sync)?\(\s*[\"']rsa[\"']|ssh-keygen\b[^#\n]*-t\s+rsa\b|openssl\s+genrsa\b",
    # rustls's ring provider has no ML-KEM: a TLS client built on it offers X25519 only. Use
    # rustls::crypto::aws_lc_rs::default_provider() (X25519MLKEM768 first).
    "tls-classical-kx": r"crypto::ring::default_provider",
}
COMPILED = re.compile("|".join(f"(?P<{name.replace('-', '_')}>{p})" for name, p in PATTERNS.items()))
# Exact literal superset of every branch in PATTERNS: C-level substring check skips non-matching files fast.
FAST_TOKENS = (
    "25519", "ED25519", "EdDSA", "P256", "P384", "P521", "ECDSA", "ecdsa", "::ec",
    "ES256", "ES384", "ES512", "P-256", "P-384", "P-521", "SecKey", "SecAttrKeyType",
    "SECP", "secp", "prime256v1", "elliptic.P", "KeyAgreement", "ECDH", "ecdh",
    "ring::agreement", "-algorithm", "snow::", "hpke::", "boringtun", "RSA", "rsa",
    "RS256", "RS384", "RS512", "PS256", "PS384", "PS512", "RsaPrivateKey",
    "generateKeyPair", "ssh-keygen", "openssl", "crypto::ring::default_provider",
)


def counts(root: Path = ROOT) -> dict[str, int]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z"], check=True, capture_output=True).stdout
    found: dict[str, int] = {}
    for rel in filter(None, out.decode().split("\0")):
        if not SOURCE.search(rel) or EXEMPT.search(rel):
            continue
        path = root / rel
        if path.is_symlink() or not path.is_file():
            continue
        try:
            text = path.read_text(errors="replace")
        except FileNotFoundError:
            continue
        if not any(tok in text for tok in FAST_TOKENS):
            continue
        n = sum(1 for _ in COMPILED.finditer(text))
        if n:
            found[rel] = n
    return found


def load(path: Path = ALLOWLIST) -> dict[str, dict]:
    return json.loads(path.read_text())["files"] if path.exists() else {}


def validate_allowlist(allow: dict[str, dict]) -> list[str]:
    out = []
    for rel, entry in sorted(allow.items()):
        if not isinstance(entry, dict):
            out.append(f"{rel}: allowlist entry must be a JSON object")
            continue
        count = entry.get("count")
        if not isinstance(count, int) or isinstance(count, bool) or count <= 0:
            out.append(f"{rel}: allowlist count must be a positive integer (got {count!r})")
        reason = entry.get("reason")
        if not isinstance(reason, str) or not reason.strip():
            out.append(f"{rel}: allowlist entry needs a non-empty reason")
        deadline = entry.get("deadline")
        if not isinstance(deadline, str):
            out.append(f"{rel}: allowlist entry needs an ISO date deadline")
        else:
            try:
                dt.date.fromisoformat(deadline)
            except ValueError:
                out.append(f"{rel}: allowlist deadline {deadline!r} is not an ISO date")
    return out


def problems(found: dict[str, int], allow: dict[str, dict]) -> list[str]:
    out = []
    for rel, n in sorted(found.items()):
        entry = allow.get(rel)
        if entry is None:
            out.append(f"{rel}: {n} classical-only signature or key exchange use(s), and the file is not on the "
                       f"allowlist: use the hybrid (ML-DSA-87 / ML-KEM-1024) form, or add the file to "
                       f"{ALLOWLIST.relative_to(ROOT)} with a reason and a deadline")
        elif n > entry["count"]:
            out.append(f"{rel}: {n} classical-only uses, allowlist {entry['count']}: a new use needs the hybrid form "
                       "or a raised count with a reason")
    return out


def overdue(allow: dict[str, dict], today: dt.date) -> list[str]:
    return [f"{rel}: deadline {entry['deadline']} passed ({entry['reason']})"
            for rel, entry in sorted(allow.items()) if dt.date.fromisoformat(entry["deadline"]) < today]


def main(argv: list[str]) -> int:
    doc = json.loads(ALLOWLIST.read_text()) if ALLOWLIST.exists() else {"files": {}}
    allow = doc["files"]
    invalid = validate_allowlist(allow)
    if invalid:
        for line in invalid:
            print(f"::error::{line}")
        return 1
    found = counts()
    if "--update" in argv:
        doc["files"] = {rel: {**entry, "count": min(entry["count"], found[rel])}
                        for rel, entry in allow.items() if found.get(rel)}
        ALLOWLIST.write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n")
        return 0
    bad = problems(found, allow)
    late = overdue(allow, dt.date.today())
    for line in bad:
        print(f"::error::{line}")
    for line in late:
        print(("::error::" if "--deadlines" in argv else "::warning::") + line)
    stale = sorted(rel for rel in allow if rel not in found)
    if stale:
        print(f"::notice::{len(stale)} allowlisted file(s) no longer match; run with --update: {', '.join(stale[:5])}")
    if bad or ("--deadlines" in argv and late):
        return 1
    print(f"classical crypto: {len(found)} files, {sum(found.values())} uses, all on the allowlist"
          + (f"; {len(late)} past deadline" if late else ""))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
