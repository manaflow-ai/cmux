#!/usr/bin/env python3
"""One step of the Cloud machine channel by hand, straight to a named share of a named build.

`cmux-machine-channel.py step` widens one ring by one step (1, 10, 50, 100) once its share is 30 minutes old. A person
who has counted the machines asks for the share itself: .github/workflows/cloud-machine-rollout-step.yml with `commit`
and `to`. This runs that same step with no minimum age, so each of its other checks still decides (the inventory is
the build's own, no update failed, no turn lost, our own machines first), then writes the share asked for. Customers
move only on at least CUSTOMER_MIN_UPDATED updated machines. Anything else is refused with why, and nothing is signed.

usage: cloud-machine-step-to.py --commit SHA --to internal-100|customer-50|... --verified FILE
           --current FILE --keys FILE --inventory FILE --out FILE
"""
import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

CHANNEL_PY = Path(__file__).resolve().parents[1] / "ci" / "cmux-machine-channel.py"
CUSTOMER_MIN_UPDATED = 20
TO = re.compile(r"(internal|customer)-(1|10|50|100)")


def shares(rollout):
    """Each ring's share in a rollout field that names both rings."""
    return {"customer": rollout["pct"], "internal": rollout["rings"]["internal"]["pct"]}


def widened(payload, ring, pct, before):
    """PAYLOAD (what `step` wrote) with RING at PCT; ValueError when the step moved the other ring or PCT is no wider."""
    after = shares(payload["rollout"])
    other = "internal" if ring == "customer" else "customer"
    if after[other] != before[other]:
        raise ValueError(f"the next step is {other}'s ({before[other]}% to {after[other]}%), not {ring}'s")
    if pct <= before[ring]:
        raise ValueError(f"{ring} is at {before[ring]}% already")
    now = {**after, ring: pct}
    return payload | {"rollout": {"pct": now["customer"], "rings": {"internal": {"pct": now["internal"]}}}}


def main(argv):
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    for name in ("--commit", "--to", "--verified", "--current", "--keys", "--inventory", "--out"):
        p.add_argument(name, required=True)
    args = p.parse_args(argv)

    def refuse(why):
        print(f"cloud-machine-step-to: refused: {why}", file=sys.stderr)
        return 1

    want = TO.fullmatch(args.to)
    if not want:
        return refuse(f"--to {args.to!r} is not RING-SHARE (internal or customer; 1, 10, 50 or 100)")
    channel = json.loads(Path(args.verified).read_text())
    if args.commit != channel["commit"]:
        return refuse(f"the channel names {channel['commit']}, not {args.commit or 'a commit (name it)'}")
    ring, pct = want[1], int(want[2])
    before = shares(channel["rollout"])
    step = subprocess.run([sys.executable, str(CHANNEL_PY), "step", "--current", args.current, "--keys", args.keys,
                           "--inventory", args.inventory, "--out", args.out, "--min-seconds", "0",
                           "--min-updated", str(CUSTOMER_MIN_UPDATED if ring == "customer" else 1)],
                          capture_output=True, text=True)
    if step.returncode != 0:
        return refuse(step.stderr.strip() or f"the step ended {step.returncode}")
    out = Path(args.out)
    try:
        value = widened(json.loads(out.read_text()), ring, pct, before)
    except ValueError as why:
        out.unlink()
        return refuse(why)
    out.write_text(json.dumps(value, sort_keys=True, separators=(",", ":")))
    print(f"cloud-machine-step-to: {args.commit[:12]} {ring} {before[ring]}% -> {pct}%", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
