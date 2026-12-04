#!/usr/bin/env python3
"""Print where each test shard of a `cmux ios verify` record ran: an ios-live slot (and how long it waited for the
slot) or the fleet simulator queue (its step id). cmux-next-ios-verify-auto.yml writes this into the run summary, so
the slot route's share of proofs and their wait read from the run summaries."""

import json
import sys


def lines(record: dict) -> list[str]:
    out = []
    for r in record.get("runs") or []:
        if r.get("mode") != "test":
            continue
        if r.get("route") == "ios-live slot":
            out.append(f"- {r.get('name')}: ios-live slot, waited {r.get('slot_wait_s', '?')} s, ran "
                       f"{r.get('run_s', '?')} s, {r.get('result')}")
        else:
            out.append(f"- {r.get('name')}: fleet simulator queue, step {r.get('step') or '?'}, {r.get('result')}")
    slots = sum(1 for r in record.get("runs") or [] if r.get("route") == "ios-live slot")
    if out:
        out.insert(0, f"test shards: {slots} of {len(out)} on an ios-live slot")
    return out


def main(argv: list[str]) -> int:
    try:
        record = json.load(open(argv[1]))
    except (OSError, ValueError, IndexError) as e:
        print(f"ios verify routes: no record ({e})", file=sys.stderr)
        return 1
    print("\n".join(lines(record)))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
