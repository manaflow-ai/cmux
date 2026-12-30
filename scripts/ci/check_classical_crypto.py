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

import contextlib
import datetime as dt
import json
import multiprocessing
import os
import re
import shutil
import stat
import subprocess
import sys
import threading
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
}
COMPILED = re.compile("|".join(f"(?P<{name.replace('-', '_')}>{p})" for name, p in PATTERNS.items()))
# Exact literal superset of every branch in PATTERNS (avoiding short substrings like "rsa" that match
# unrelated words such as "conversation"): used for git-grep prefiltering and fast fallback filtering.
FAST_TOKENS = (
    "25519", "ED25519", "EdDSA",
    "P256.", "P384.", "P521.", "ECDSA_P", "::ecdsa", "::ecdh",
    "ES256", "ES384", "ES512", "P-256", "P-384", "P-521",
    "SecKeyCreateSignature", "SecKeyVerifySignature", "SecAttrKeyType",
    "SECP", "secp", "prime256v1", "ecdsa.Sign", "elliptic.P",
    "ecdsaSignatureMessageX962", "crypto/ecdsa", "crypto/ecdh",
    "ECDH", "ring::agreement", "ecdhKeyExchange", "-algorithm",
    "snow::", "hpke::", "boringtun",
    "RSASSA-PKCS1", "RSA-PSS", "RSA-OAEP",
    "RS256", "RS384", "RS512", "PS256", "PS384", "PS512",
    "rsa::", "RsaPrivateKey", "ring::signature::RSA_",
    "rsaSignatureMessage", "crypto/rsa",
    "generateKeyPair", "ssh-keygen", "ecparam", "genrsa",
)
_SOURCE_EXTS = frozenset((
    "rs", "swift", "ts", "tsx", "js", "mjs", "cjs", "py", "go", "sh",
    "kt", "java", "c", "cc", "cpp", "m", "mm", "h",
))
_SOURCE_PATHSPECS = tuple(f"*.{ext}" for ext in sorted(_SOURCE_EXTS))
_FAST_TOKENS_BYTES_RE = re.compile(b"|".join(re.escape(tok.encode("ascii")) for tok in FAST_TOKENS))
_POOL_ROOT = ""
_POOL_PREFILTERED = True


def _usable_cpus() -> int:
    try:
        _ci_dir = os.path.dirname(os.path.abspath(__file__))
        if _ci_dir not in sys.path:
            sys.path.insert(0, _ci_dir)
        from ci_process_tree import usable_cpus as _slot_usable_cpus
        cpus = _slot_usable_cpus()
    except ImportError:
        try:
            cpus = len(os.sched_getaffinity(0))
        except (AttributeError, OSError):
            cpus = os.cpu_count() or 1
    raw = (os.environ.get("CMUX_CI_CPU_BUDGET") or "").strip()
    if raw.isdigit() and int(raw) > 0:
        cpus = min(cpus, int(raw))
    return max(1, cpus)


@contextlib.contextmanager
def _managed_fork_pool(workers: int):
    pool = multiprocessing.get_context("fork").Pool(processes=workers)
    try:
        yield pool
    except BaseException:
        pool.terminate()
        pool.join()  # bounded: pool workers terminated above
        raise
    else:
        pool.close()
        pool.join()  # bounded: pool closed after all chunks finished


def _rg_candidate_files(root_str: str) -> list[str] | None:
    if shutil.which("rg") is None:
        return None
    try:
        ls = subprocess.run(
            ["git", "-C", root_str, "-c", "core.quotePath=false", "ls-files", "-s", "-z", "--", *_SOURCE_PATHSPECS],
            check=False,
            capture_output=True,
            timeout=30,
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if ls.returncode != 0:
        return None
    tracked_regular: set[str] = set()
    for entry in ls.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not entry:
            continue
        meta, sep, rel = entry.partition("\t")
        if not sep or not rel:
            continue
        if meta.split(" ", 1)[0] in ("100644", "100755"):
            tracked_regular.add(rel)
    if not tracked_regular:
        return []
    cmd = ["rg", "--no-config", "--no-ignore", "--hidden", "--case-sensitive", "-a", "-l", "-F", "-0", "-g", "!.git/**"]
    for spec in _SOURCE_PATHSPECS:
        cmd.extend(["-g", spec])
    for tok in FAST_TOKENS:
        cmd.extend(["-e", tok])
    cmd.extend(["--", "."])
    try:
        res = subprocess.run(
            cmd,
            cwd=root_str,
            check=False,
            capture_output=True,
            timeout=60,
            env=dict(os.environ, LC_ALL="C"),
        )
    except (OSError, subprocess.TimeoutExpired):
        return None
    if res.returncode not in (0, 1):
        return None
    hits: list[str] = []
    for raw_rel in res.stdout.decode("utf-8", errors="surrogateescape").split("\0"):
        if not raw_rel:
            continue
        rel = raw_rel[2:] if raw_rel.startswith("./") else raw_rel
        if rel in tracked_regular:
            hits.append(rel)
    hits.sort()
    return hits


def _candidate_files(root_str: str) -> tuple[list[str], bool]:
    """Return tracked candidate paths and whether prefiltering by FAST_TOKENS already ran."""
    rg_hits = _rg_candidate_files(root_str)
    if rg_hits is not None:
        return rg_hits, True
    cmd = ["git", "-C", root_str, "grep", "-a", "-l", "-z", "-F", "--no-textconv"]
    for tok in FAST_TOKENS:
        cmd.extend(["-e", tok])
    cmd.append("--")
    cmd.extend(_SOURCE_PATHSPECS)
    try:
        res = subprocess.run(cmd, check=False, capture_output=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        res = None
    if res is not None and res.returncode in (0, 1):
        return [rel for rel in res.stdout.decode("utf-8", errors="replace").split("\0") if rel], True
    out = subprocess.run(["git", "-C", root_str, "ls-files", "-z"], check=True, capture_output=True, timeout=120).stdout
    return [rel for rel in out.decode("utf-8", errors="replace").split("\0") if rel], False


def _count_chunk(rels: list[str]) -> list[tuple[str, int]]:
    root_str = _POOL_ROOT
    prefiltered = _POOL_PREFILTERED
    join = os.path.join
    lstat = os.lstat
    isreg = stat.S_ISREG
    fast_re = _FAST_TOKENS_BYTES_RE
    compiled = COMPILED
    out: list[tuple[str, int]] = []
    for rel in rels:
        full = join(root_str, rel)
        try:
            st = lstat(full)
        except OSError:
            continue
        if not isreg(st.st_mode):
            continue
        try:
            with open(full, "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        if not prefiltered and fast_re.search(raw) is None:
            continue
        text = raw.decode("utf-8", errors="replace")
        if "\r" in text:
            text = text.replace("\r\n", "\n").replace("\r", "\n")
        n = sum(1 for _ in compiled.finditer(text))
        if n:
            out.append((rel, n))
    return out


def counts(root: Path = ROOT) -> dict[str, int]:
    global _POOL_ROOT, _POOL_PREFILTERED
    root_str = str(root)
    rels, prefiltered = _candidate_files(root_str)
    filtered: list[str] = []
    for rel in rels:
        dot = rel.rfind(".")
        if dot == -1 or rel[dot + 1:] not in _SOURCE_EXTS:
            continue
        if EXEMPT.search(rel):
            continue
        filtered.append(rel)
    if not filtered:
        return {}
    workers = min(_usable_cpus(), 8)
    _POOL_ROOT = root_str
    _POOL_PREFILTERED = prefiltered
    try:
        if (
            len(filtered) >= 64
            and workers >= 2
            and sys.platform != "win32"
            and threading.active_count() == 1
            and not multiprocessing.current_process().daemon
            and getattr(sys.modules.get(__name__), "_count_chunk", None) is _count_chunk
        ):
            # Round-robin striping balances large generated files evenly across workers.
            chunks = [filtered[i::workers] for i in range(workers)]
            try:
                with _managed_fork_pool(workers) as pool:
                    batches = pool.map(_count_chunk, chunks)
                pairs = [pair for batch in batches for pair in batch]
            except (OSError, ValueError):
                pairs = _count_chunk(filtered)
        else:
            pairs = _count_chunk(filtered)
    finally:
        _POOL_ROOT = ""
        _POOL_PREFILTERED = True
    return dict(pairs)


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


def _load_prism_cache():
    try:
        ci_dir = os.path.dirname(os.path.abspath(__file__))
        if ci_dir not in sys.path:
            sys.path.insert(0, ci_dir)
        import classical_crypto_prism_cache as _pc
        return _pc
    except Exception:
        return None


def main(argv: list[str]) -> int:
    doc = json.loads(ALLOWLIST.read_text()) if ALLOWLIST.exists() else {"files": {}}
    allow = doc["files"]
    invalid = validate_allowlist(allow)
    if invalid:
        for line in invalid:
            print(f"::error::{line}")
        return 1

    today = dt.date.today()
    prism_cache = None
    probe = None
    if "--update" not in argv:
        prism_cache = _load_prism_cache()
        if prism_cache is not None:
            probe = prism_cache.probe_verdict(
                repo_root=ROOT,
                script_path=Path(os.path.abspath(__file__)),
                allowlist_path=ALLOWLIST,
                deadlines=("--deadlines" in argv),
                today_iso=today.isoformat(),
            )
            if probe.get("hit"):
                for line in probe["lines"]:
                    print(line)
                return 0

    found = counts()
    if "--update" in argv:
        doc["files"] = {rel: {**entry, "count": min(entry["count"], found[rel])}
                        for rel, entry in allow.items() if found.get(rel)}
        ALLOWLIST.write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n")
        return 0
    bad = problems(found, allow)
    late = overdue(allow, today)
    out_lines: list[str] = []
    for line in bad:
        print(f"::error::{line}")
    for line in late:
        rendered = ("::error::" if "--deadlines" in argv else "::warning::") + line
        print(rendered)
        out_lines.append(rendered)
    stale = sorted(rel for rel in allow if rel not in found)
    if stale:
        rendered = f"::notice::{len(stale)} allowlisted file(s) no longer match; run with --update: {', '.join(stale[:5])}"
        print(rendered)
        out_lines.append(rendered)
    if bad or ("--deadlines" in argv and late):
        return 1
    summary = (
        f"classical crypto: {len(found)} files, {sum(found.values())} uses, all on the allowlist"
        + (f"; {len(late)} past deadline" if late else "")
    )
    print(summary)
    out_lines.append(summary)
    if prism_cache is not None and probe and probe.get("digest"):
        prism_cache.publish_pass(digest=probe["digest"], lines=out_lines)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))

