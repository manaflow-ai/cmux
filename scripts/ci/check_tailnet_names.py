#!/usr/bin/env python3
"""No new tailnet name or tailnet address in a tracked file of this public repository.

A MagicDNS name (`HOST.TAILNET.ts.net`) or a tailnet address (100.64.0.0/10) of our own machines tells everyone
which machines we run and where to knock (Leo, 2026-12-05: "why are a lot of these infra ones still in the monorepo
tho?"). Product code and tests that need such a name use a placeholder tailnet, which passes everywhere:

    names      a tailnet label that is example, example-tailnet, tail, tailnet, test, other, another, evil, a
               single letter, or `tail` and one to four digits (tail1234.ts.net, vm.tail.ts.net, host.example.ts.net)
    addresses  100.64.0.0 to 100.64.0.255, the 100.64.0.0/10 range itself, and 100.100.100.100 (Tailscale's own
               resolver, the same on every tailnet); reserved addresses no node ever has (is_reserved: Tailscale's
               service and ChromeOS ranges, the top edge of the range, leading-zero forms) are not counted either

Every other name and address is counted per tracked file and compared with the baseline,
scripts/ci/tailnet-names-baseline.json (infra-only; deleted-ref-ok: cmux's copy runs with an empty baseline):
a file over its count, or a new file with a match, fails. A count may only go down: `--update` writes lower counts
(it never raises one). The log names the file and its count, never the match.

A check reads only the files the checked commit changed against its first parent (a pull request's synthetic merge
commit against its base, a push against the commit before it), so the guard stays seconds long; with no parent in
the checkout, or with `--all`, it reads every tracked file. `--update` always reads every tracked file.

Fleet host names are checked by the private-names job (.github/workflows/private-names.yml): that list is private
and is never written into this repository.
"""
from __future__ import annotations

import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
BASELINE = ROOT / "scripts/ci/tailnet-names-baseline.json"  # deleted-ref-ok: infra-only, read only if present
SELF = (
    "scripts/ci/check_tailnet_names.py",
    "scripts/ci/tailnet-names-baseline.json",  # deleted-ref-ok: infra-only, absent in cmux's copy
    "tests/test_check_tailnet_names.py",
)
# git grep -P (PCRE): one pattern for both kinds, filtered in Python. -E (POSIX ERE) on this tree took over 15
# minutes on a CI runner; -P takes about a minute.
GREP = r"[A-Za-z0-9_-]+\.ts\.net|\b100\.(?:6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}\b"
NAME = re.compile(r"([A-Za-z0-9_-]+)\.ts\.net$", re.I)
PLACEHOLDER_TAILNET = re.compile(r"^(example(-tailnet)?|tail(net)?|tail\d{1,4}|test|other(-tailnet)?|another|evil|[a-z])$", re.I)
PLACEHOLDER_ADDRESS = re.compile(r"^(100\.64\.0\.\d{1,3}|100\.100\.100\.100)$")


def is_reserved(address: str) -> bool:
    """An address no tailnet node ever has: Tailscale's service ranges 100.100.0.0/24 and 100.100.100.0/24 (the
    resolver, the cloud metadata address), the ChromeOS range 100.115.92.0/23 Tailscale leaves out, the top edge of
    100.64.0.0/10 (100.127.255.254 and .255), and a non-canonical form with a leading-zero octet, which is no address.
    Tests of range checks need these verbatim; a real node address is never one of them."""
    parts = address.split(".")
    if any(len(p) > 1 and p.startswith("0") for p in parts):
        return True
    a, b, c, d = (int(p) for p in parts)
    return ((b == 100 and c in (0, 100)) or (b == 115 and c in (92, 93))
            or (b == 127 and c == 255 and d >= 254))


def is_private(match: str) -> bool:
    m = NAME.search(match)
    if m:
        return not PLACEHOLDER_TAILNET.match(m.group(1))
    return not (PLACEHOLDER_ADDRESS.match(match) or is_reserved(match))


def changed(root: Path = ROOT) -> list[str] | None:
    """The files HEAD changed against its first parent, or None when the checkout has no parent."""
    parent = subprocess.run(["git", "-C", str(root), "rev-parse", "-q", "--verify", "HEAD^"],
                            capture_output=True, text=True, check=False)
    if parent.returncode:
        return None
    diff = subprocess.run(["git", "-C", str(root), "-c", "core.quotePath=false", "diff", "--name-only",
                           "--diff-filter=d", "-z", "HEAD^", "HEAD"], capture_output=True, text=True, check=False)
    return None if diff.returncode else [p for p in diff.stdout.split("\0") if p]


def counts(root: Path = ROOT, paths: list[str] | None = None) -> dict[str, int]:
    if paths == []:
        return {}
    spec = ["--", *(f":(literal){p}" for p in paths)] if paths else []
    done = subprocess.run(["git", "-C", str(root), "-c", "core.quotePath=false", "grep", "-I", "-o", "-P", GREP, *spec],
                          capture_output=True, text=True, check=False)
    if done.returncode not in (0, 1):
        raise SystemExit(f"check_tailnet_names: git grep failed: {done.stderr.strip()[:300]}")
    found: dict[str, int] = {}
    for row in done.stdout.splitlines():
        rel, _, match = row.rpartition(":")
        if rel and rel not in SELF and is_private(match):
            found[rel] = found.get(rel, 0) + 1
    return found


def problems(found: dict[str, int], baseline: dict[str, int]) -> list[str]:
    return [f"{rel}: {n} tailnet name(s) or address(es), baseline {baseline.get(rel, 0)}"
            for rel, n in sorted(found.items()) if n > baseline.get(rel, 0)]


def main(argv: list[str]) -> int:
    baseline = json.loads(BASELINE.read_text()) if BASELINE.exists() else {}
    full = "--update" in argv or "--all" in argv
    found = counts(paths=None if full else changed())
    if "--update" in argv:
        lowered = {rel: min(n, found.get(rel, 0)) for rel, n in baseline.items() if found.get(rel, 0)}
        if "--init" in argv and not baseline:
            lowered = found
        BASELINE.write_text(json.dumps(dict(sorted(lowered.items())), indent=1) + "\n")
        return 0
    bad = problems(found, baseline)
    if bad:
        print("check_tailnet_names: a tailnet name or address of a real tailnet is in a tracked file of this public "
              "repository. Use a placeholder (vm.tail1234.ts.net, host.example.ts.net, 100.64.0.x) or read it "
              "from the environment or the person's settings:")
        for line in bad:
            print(f"  {line}")
        return 1
    print(f"check_tailnet_names: ok ({sum(found.values())} known matches in {len(found)} files, none new{'' if full else ' in the files this commit changed'})")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
