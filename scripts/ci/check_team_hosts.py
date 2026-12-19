#!/usr/bin/env python3
"""No new hard-coded team host in cmux-tui or OptChat product code.

A team machine's name or tailnet address in product code sends every person's traffic to a
host they cannot reach and that is not theirs (2026-11-22: the open-source brains defaulted
to the team account gateway, a teammate's Mac mini, port 31415). A model gateway or router comes from
the person's own settings.

The check counts each pattern per tracked file under cmux-tui/ and Native/OptChat/ and
compares with scripts/ci/team-hosts-baseline.json: a file over its count, or a new file with
a match, fails. Tests (a tests/ dir, *_test.rs, tests.rs), fixtures, docs (*.md), the generated egress
host list (cmux-egress/hosts.txt, a copy of docs/privacy.md) and measure/eval tooling are exempt. A
#[cfg(test)] module inside a source file is not exempt: its count goes in the baseline. A count may
only go down: run with --update to write lower counts (it never raises one). The org name is
not a pattern: it is in hundreds of repository URLs.

The names themselves are not in this public repository: each word of a file (a run of letters, digits
and dashes, or a dotted IPv4 address) is hashed and compared with TEAM_HOST_SHA256, the SHA-256 of
each team name and address.
"""
from __future__ import annotations

from collections import Counter
import hashlib
import json
import multiprocessing
import os
import re
import subprocess
import sys
import threading
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASELINE = ROOT / "scripts/ci/team-hosts-baseline.json"
TREES = ("cmux-tui/", "Native/OptChat/")
WORD = re.compile(r"\d{1,3}(?:\.\d{1,3}){3}|[A-Za-z0-9][A-Za-z0-9-]*")
# SHA-256 of the team gateway machine's name, the team tailnet's label and the machine's tailnet address.
TEAM_HOST_SHA256 = frozenset({
    "689b97796a7846c3f5fc78730d8ecc6cb308c0dc5fe2918f460c83529e6e8392",
    "0134bd70a9fdd688f4c45fb20fe689b4f0766baa891e07009659e2e2a37d6408",
    "d47dc666d19259864a893ae85dd811af8174f6a31cfb0c3bbff5e3063a2c3e3e",
})


_TEAM_HOST_DIGESTS = frozenset(bytes.fromhex(h) for h in TEAM_HOST_SHA256)


def matches(text: str, hashes: frozenset[str] = TEAM_HOST_SHA256) -> int:
    digests = _TEAM_HOST_DIGESTS if hashes is TEAM_HOST_SHA256 else frozenset(bytes.fromhex(h) for h in hashes)
    sha256 = hashlib.sha256
    total = 0
    for word, count in Counter(WORD.findall(text)).items():
        if sha256(word.encode()).digest() in digests:
            total += count
    return total
EXEMPT = re.compile(
    r"(^|/)(tests?|fixtures?|testdata|evals?|measure|examples)/|_tests?\.(rs|py)$|(^|/)tests\.rs$|^cmux-tui/crates/cmux-egress/hosts\.txt$|(^|/)test_[^/]*\.py$|\.md$"
)


_WORD_B = re.compile(rb"\d{1,3}(?:\.\d{1,3}){3}|[A-Za-z0-9][A-Za-z0-9-]*")
_POOL_ROOT = ""
_POOL_DIGESTS: frozenset[bytes] = frozenset()


def _scan_team_host_chunk(rels: list[str]) -> list[tuple[str, int]]:
    root_str = _POOL_ROOT
    digests = _POOL_DIGESTS
    sha256 = hashlib.sha256
    word_hit_b: dict[bytes, bool] = {}
    out_hits: list[tuple[str, int]] = []
    for rel in rels:
        try:
            with open(os.path.join(root_str, rel), "rb") as handle:
                raw = handle.read()
        except OSError:
            continue
        n = 0
        if raw.isascii():
            for word_b, count in Counter(_WORD_B.findall(raw)).items():
                hit = word_hit_b.get(word_b)
                if hit is None:
                    hit = sha256(word_b).digest() in digests
                    word_hit_b[word_b] = hit
                if hit:
                    n += count
        else:
            text = raw.decode("utf-8", errors="replace")
            for word, count in Counter(WORD.findall(text)).items():
                word_b = word.encode()
                hit = word_hit_b.get(word_b)
                if hit is None:
                    hit = sha256(word_b).digest() in digests
                    word_hit_b[word_b] = hit
                if hit:
                    n += count
        if n:
            out_hits.append((rel, n))
    return out_hits


def counts(root: Path = ROOT) -> dict[str, int]:
    global _POOL_ROOT, _POOL_DIGESTS
    root_str = str(root)
    out = subprocess.run(["git", "-C", root_str, "ls-files", "-z", "--", *TREES],
                         check=True, capture_output=True).stdout.decode("utf-8", errors="replace").split("\0")
    rels = [rel for rel in out if rel and not EXEMPT.search(rel)]
    digests = frozenset(bytes.fromhex(h) for h in TEAM_HOST_SHA256)
    _POOL_ROOT = root_str
    _POOL_DIGESTS = digests
    found: dict[str, int] = {}
    if (
        len(rels) >= 128
        and sys.modules.get(__name__) is not None
        and len(threading.enumerate()) == 1
    ):
        workers = min(os.cpu_count() or 1, 8)
        if workers > 1:
            try:
                ctx = multiprocessing.get_context("fork")
                chunk_size = max(32, (len(rels) + workers - 1) // workers)
                chunks = [rels[i:i + chunk_size] for i in range(0, len(rels), chunk_size)]
                with ctx.Pool(processes=workers) as pool:
                    for group in pool.map(_scan_team_host_chunk, chunks):
                        for rel, n in group:
                            found[rel] = n
                return found
            except Exception:
                pass
    for rel, n in _scan_team_host_chunk(rels):
        found[rel] = n
    return found


def problems(found: dict[str, int], baseline: dict[str, int]) -> list[str]:
    return [f"{rel}: {n} team host match(es), baseline {baseline.get(rel, 0)}"
            for rel, n in sorted(found.items()) if n > baseline.get(rel, 0)]


def main(argv: list[str]) -> int:
    baseline = json.loads(BASELINE.read_text()) if BASELINE.exists() else {}
    found = counts()
    if "--update" in argv:
        lowered = {rel: min(n, found.get(rel, 0)) for rel, n in baseline.items() if found.get(rel, 0)}
        BASELINE.write_text(json.dumps(dict(sorted(lowered.items())), indent=1) + "\n")
        return 0
    bad = problems(found, baseline)
    if bad:
        print("check_team_hosts: a team host is hard-coded in product code (read it from the person's settings):")
        for line in bad:
            print(f"  {line}")
        return 1
    print(f"check_team_hosts: ok ({sum(found.values())} known matches in {len(found)} files, none new)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
