#!/usr/bin/env python3
"""Pick a free wired fleet Mac pair for a screen-share pair run.

A pair step pins each half to its Mac with --pin-strict, and the controller answers 409 when a pinned Mac is under
an exclusive lease that outlasts the placement SLO (2026-12-14: a run named a viewer Mac while a reboot lease held it, so the viewer half never ran and the host half waited 30 min for its partner). The dispatcher must
not name a leased Mac, so this reads the controller's own state and picks for it:

    screen_share_pick_pair.py WORKERS.json LEASES.json WANT_HOST WANT_VIEWER

WORKERS.json is `cmux-ci workers` (a JSON object by name, after an optional header line), LEASES.json is
`cmux-ci lease list --json --active`. WANT_HOST / WANT_VIEWER are the dispatch inputs; `auto` or empty means any.
A wanted Mac that is free is kept. Otherwise a pair is taken from the Macs that are online, healthy, labelled
screen-eval-granted and under no active lease, whose private LAN addresses share a /24 (wired, one LAN).

Prints `HOST VIEWER` and exits 0, or prints the reason on stderr and exits 3 when no free pair exists.
"""
from __future__ import annotations

import ipaddress
import json
import sys

LABEL = "screen-eval-granted"
TAILNET = ipaddress.ip_network("100.64.0.0/10")


def load_json(path: str):
    text = open(path).read()
    start = min([i for i in (text.find("{"), text.find("[")) if i >= 0] or [0])
    return json.JSONDecoder().raw_decode(text[start:])[0]


def lans(row: dict) -> set:
    out = set()
    for a in row.get("addrs") or []:
        try:
            ip = ipaddress.ip_address(a)
        except ValueError:
            continue
        if ip.version == 4 and ip.is_private and ip not in TAILNET:
            out.add(ipaddress.ip_network(f"{ip}/24", strict=False))
    return out


def leased(leases) -> dict:
    rows = leases.get("leases", []) if isinstance(leases, dict) else (leases or [])
    held = {}
    for lease in rows:
        for h in lease.get("hosts") or []:
            held[h] = f"{lease.get('owner', '?')} until {lease.get('until', '?')}"
    return held


def pick(workers: dict, leases, want_host: str = "", want_viewer: str = ""):
    """(host, viewer, notes) or (None, None, notes)."""
    held = leased(leases)
    notes = []
    free = {}
    for name, row in sorted(workers.items()):
        if not isinstance(row, dict) or LABEL not in (row.get("labels") or []):
            continue
        if name in held:
            notes.append(f"{name} skipped: leased by {held[name]}")
            continue
        if not (row.get("online") and row.get("healthy")):
            continue
        if lans(row):
            free[name] = lans(row)
    want_host = "" if want_host in ("", "auto") else want_host
    want_viewer = "" if want_viewer in ("", "auto") else want_viewer
    for w in (want_host, want_viewer):
        if w and w not in free:
            notes.append(f"{w} asked for but not free: {'leased by ' + held[w] if w in held else 'offline, unhealthy, ungranted or with no LAN address'}")
    hosts = [want_host] if want_host in free else sorted(free)
    viewers = [want_viewer] if want_viewer in free else sorted(free)
    for wanted_first in (True, False):
        for h in hosts if wanted_first else sorted(free):
            for v in viewers if wanted_first else sorted(free):
                if h != v and free[h] & free[v]:
                    return h, v, notes
    notes.append(f"no two free {LABEL} Macs share a LAN (free: {', '.join(sorted(free)) or 'none'})")
    return None, None, notes


def main(argv) -> int:
    if len(argv) != 5:
        print(__doc__.strip().splitlines()[0], file=sys.stderr)
        return 2
    try:
        workers, leases = load_json(argv[1]), load_json(argv[2])
    except (OSError, ValueError) as e:
        print(f"cannot read the controller's state: {e}", file=sys.stderr)
        return 3
    host, viewer, notes = pick(workers, leases, argv[3], argv[4])
    for n in notes:
        print(n, file=sys.stderr)
    if not host:
        return 3
    print(host, viewer)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
