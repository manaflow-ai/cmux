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
each team name and address. Separately, a private MagicDNS suffix anywhere in tracked text
fails, including in test data and docs. Use a synthetic suffix in examples.
"""
from __future__ import annotations

import hashlib
import json
import re
import subprocess
import sys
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


def matches(text: str, hashes: frozenset[str] = TEAM_HOST_SHA256) -> int:
    return sum(1 for word in WORD.findall(text) if hashlib.sha256(word.encode()).hexdigest() in hashes)
EXEMPT = re.compile(
    r"(^|/)(tests?|fixtures?|testdata|evals?|measure|examples)/|_tests?\.(rs|py)$|(^|/)tests\.rs$|^cmux-tui/crates/cmux-egress/hosts\.txt$|(^|/)test_[^/]*\.py$|\.md$"
)


def counts(root: Path = ROOT) -> dict[str, int]:
    out = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", *TREES],
                         check=True, capture_output=True).stdout.decode().split("\0")
    found: dict[str, int] = {}
    for rel in filter(None, out):
        if EXEMPT.search(rel):
            continue
        try:
            text = (root / rel).read_text(errors="replace")
        except (OSError, UnicodeError):
            continue
        n = matches(text)
        if n:
            found[rel] = n
    return found


def private_tailnet_files(root: Path = ROOT, hashes: frozenset[str] = TEAM_HOST_SHA256) -> list[str]:
    result = subprocess.run(
        ["git", "-C", str(root), "grep", "-I", "-i", "-o", "-z", "-E", r"[a-z0-9-]+\.ts\.net"],
        capture_output=True, text=True, check=False,
    )
    if result.returncode not in (0, 1):
        result.check_returncode()
    files = set()
    for match in result.stdout.splitlines():
        path, _, suffix = match.partition("\0")
        if matches(suffix.lower(), hashes):
            files.add(path)
    return sorted(files)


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
    bad.extend(f"{path}: private tailnet name (use an example in fixtures)" for path in private_tailnet_files())
    if bad:
        print("check_team_hosts: a team host is hard-coded in source:")
        for line in bad:
            print(f"  {line}")
        return 1
    print(f"check_team_hosts: ok ({sum(found.values())} known matches in {len(found)} files, none new)")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
