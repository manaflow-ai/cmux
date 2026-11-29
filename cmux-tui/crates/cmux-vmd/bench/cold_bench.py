#!/usr/bin/env python3
"""Bench the cmux-vmd cold tier (brief row 2): snapshot p50, store put and get MB/s, and a
restore from the store on another host. Stdlib only; drives the daemon's HTTP API.

Host A (the daemon runs with --r2-env pointing at the store):
  cold_bench.py push --api http://127.0.0.1:7070 --token-file /etc/cmux-vmd/token --n 20 > a.json
Host B (another host, same store):
  cold_bench.py restore --api http://127.0.0.1:7070 --token-file /etc/cmux-vmd/token --from a.json > b.json

push: create a machine and dirty some guest memory; take N snapshots (p50, p90); push the last
one cold (put MB/s, raw and on the wire), then push it again (a dedupe pass: nothing moves);
pause the machine to disk and push it. It prints the ids that restore needs.
restore: pull the snapshot (get MB/s), fork it, restore the machine paused on disk, resume it,
and run a command in it, timing each step and the end-to-end restore.
"""

import argparse
import json
import statistics
import sys
import time
import urllib.request


class Api:
    def __init__(self, base, token):
        self.base, self.token = base.rstrip("/"), token

    def call(self, method, path, body=None, timeout=1800):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(self.base + path, data=data, method=method)
        req.add_header("Authorization", f"Bearer {self.token}")
        if data is not None:
            req.add_header("Content-Type", "application/json")
        t = time.monotonic()
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                raw = r.read()
        except urllib.error.HTTPError as e:
            sys.exit(f"{method} {path}: HTTP {e.code}: {e.read()[:500].decode(errors='replace')}")
        ms = (time.monotonic() - t) * 1000
        return (json.loads(raw) if raw else {}), ms


def pct(xs, p):
    xs = sorted(xs)
    return xs[min(len(xs) - 1, int(round(p / 100 * (len(xs) - 1))))]


def summary(xs):
    return {"n": len(xs), "p50": round(statistics.median(xs), 1), "p90": round(pct(xs, 90), 1),
            "min": round(min(xs), 1), "max": round(max(xs), 1)}


def machine_id(resp):
    m = resp.get("machine", resp)
    return m["id"]


def snapshot_id(resp):
    s = resp.get("snapshot", resp)
    return s["id"]


def push(api, args):
    out = {"phase": "push", "api": args.api}
    created, ms = api.call("POST", "/v1/machines", {"name": "cold-bench", "mem_mib": args.mem_mib})
    mid = machine_id(created)
    out["create_ms"] = round(ms, 1)
    # Dirty guest memory so the snapshot is not mostly holes: a tmpfs file of random bytes.
    api.call("POST", f"/v1/machines/{mid}/exec", {
        "program": "/bin/sh",
        "args": ["-c", f"head -c {args.dirty_mib}M /dev/urandom > /dev/shm/dirt && sync"],
        "timeout_ms": 120000,
    })
    snaps, sids = [], []
    for _ in range(args.n):
        r, ms = api.call("POST", f"/v1/machines/{mid}/snapshot")
        snaps.append(ms)
        sids.append(snapshot_id(r))
    out["snapshot_ms"] = summary(snaps)
    sid = sids[-1]
    for old in sids[:-1]:
        api.call("DELETE", f"/v1/snapshots/{old}")
    r, ms = api.call("POST", f"/v1/snapshots/{sid}/push")
    out["snapshot_push"] = {"http_ms": round(ms, 1), **r}
    r, ms = api.call("POST", f"/v1/snapshots/{sid}/push")
    out["snapshot_repush"] = {"http_ms": round(ms, 1), **r}
    api.call("POST", f"/v1/machines/{mid}/pause", {"to_disk": True})
    r, ms = api.call("POST", f"/v1/machines/{mid}/push")
    out["machine_push"] = {"http_ms": round(ms, 1), **r}
    out["snapshot_id"], out["machine_id"] = sid, mid
    print(json.dumps(out, indent=2))


def restore(api, args):
    src = json.load(open(args.from_file))
    sid, mid = src["snapshot_id"], src["machine_id"]
    out = {"phase": "restore", "api": args.api, "snapshot_id": sid, "machine_id": mid}
    r, ms = api.call("POST", f"/v1/snapshots/{sid}/pull")
    out["snapshot_pull"] = {"http_ms": round(ms, 1), **r}
    r, ms = api.call("POST", f"/v1/snapshots/{sid}/fork", {"name": "cold-bench-fork"})
    out["fork_after_pull_ms"] = round(ms, 1)
    fid = machine_id(r)
    _, ms = api.call("POST", f"/v1/machines/{fid}/exec", {"program": "/bin/true"})
    out["fork_first_exec_ms"] = round(ms, 1)
    api.call("DELETE", f"/v1/machines/{fid}")
    t = time.monotonic()
    r, ms = api.call("POST", f"/v1/machines/{mid}/restore")
    out["machine_restore"] = {"http_ms": round(ms, 1), **r}
    _, ms = api.call("POST", f"/v1/machines/{mid}/resume")
    out["resume_ms"] = round(ms, 1)
    r, ms = api.call("POST", f"/v1/machines/{mid}/exec",
                     {"program": "/bin/sh", "args": ["-c", "wc -c < /dev/shm/dirt"]})
    out["first_exec_ms"] = round(ms, 1)
    out["dirt_bytes_survived"] = r
    out["restore_to_first_exec_ms"] = round((time.monotonic() - t) * 1000, 1)
    print(json.dumps(out, indent=2))


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("phase", choices=["push", "restore"])
    p.add_argument("--api", default="http://127.0.0.1:7070")
    p.add_argument("--token-file", default="/etc/cmux-vmd/token")
    p.add_argument("--n", type=int, default=20)
    p.add_argument("--mem-mib", type=int, default=4096)
    p.add_argument("--dirty-mib", type=int, default=1024)
    p.add_argument("--from", dest="from_file")
    args = p.parse_args()
    api = Api(args.api, open(args.token_file).read().strip())
    (push if args.phase == "push" else restore)(api, args)


if __name__ == "__main__":
    main()
