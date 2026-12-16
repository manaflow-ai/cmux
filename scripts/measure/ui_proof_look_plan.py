#!/usr/bin/env python3
"""What the cmux/ui-proof look (scripts/measure/ui-proof-look.sh) does with a hot-verify plan: build or not.

Leo, 2026-12-15: the gate look uses the published NIGHTLY plus hot-verify, with no build, and its latency stays
bounded. A plan whose change needs no build (webviews only, or web plus the daemon's Rust) is looked at on a copy of
the published NIGHTLY: hot-verify look puts the web layer and the rust layer (hot-apply's daemon) in, as the fleet's
hot-verify look does. Only a plan with a Swift build a swap carries (Swift, the packages' resources or manifests,
strings), or a record= look (bench hooks in both builds), builds. A build no swap carries (FFI, helpers, web ABI)
is refused, as before.

  ui_proof_look_plan.py PLAN.json HEAD [--record]
prints one line `MODE ONTO RUST`: MODE is nightly (no build), swap (the head's Swift built and swapped in) or refuse;
ONTO is the commit a swap builds (the plan's daemon_from, else HEAD); RUST is 1 when the plan has a rust layer.
"""
from __future__ import annotations

import json
import sys

# hot-verify.py SWAP_REASONS: what a swap of the head's Swift into NIGHTLY's copy carries.
SWAP_REASONS = frozenset({"Swift", "Swift, resources or manifests", "strings"})


def decide(plan: dict, head: str, record: bool = False) -> dict:
    """The look's mode for a hot-verify plan (hot-verify.py plan --json): nightly, swap or refuse."""
    build = plan.get("build") or {}
    needs = bool(plan.get("needs_build")) and bool(build)
    rust = "rust" in (plan.get("layers") or [])
    onto = plan.get("daemon_from") or head
    if needs and not set(build) <= SWAP_REASONS:
        mode = "refuse"
    elif needs or record:
        mode = "swap"
    else:
        mode = "nightly"
    return {"mode": mode, "onto": onto, "rust": rust}


def main(argv: list[str]) -> int:
    if len(argv) not in (2, 3) or (len(argv) == 3 and argv[2] != "--record"):
        print("usage: ui_proof_look_plan.py PLAN.json HEAD [--record]", file=sys.stderr)
        return 2
    with open(argv[0]) as f:
        plan = json.load(f)
    got = decide(plan, argv[1], record=len(argv) == 3)
    print(got["mode"], got["onto"], int(got["rust"]))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
