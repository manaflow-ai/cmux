#!/usr/bin/env python3
"""The device hub's `relay entitlement` and `relay mint` lines, from its persisted Workers Logs.

workers/device-hub/src/billing.ts logs one line per relay lookup (every ticket, `/ice` refresh and `/v1/me`):
`relay entitlement: <paid|free|error>[ (<reason>)]`. A share that times out because neither side got STUN/TURN
starts here: was the caller seen as paid, free, or did billing fail? When it was paid, workers/device-hub/src/turn.ts
says why no relay came: `relay mint: platform failed (<reason>)`, `relay mint: none (no local key)` (TURN_KEY_* unset)
or `relay mint: local failed (<reason>)`. This reads one UTC window (at most 60 minutes) of cmux-device-hub (or -dev)
and prints each such line with its time, request path, outcome and colo, then the counts per line, then one row per
route (ids as :id) with its count, status, outcome and wall and CPU time: a socket open that times out reads there;
then which kinds of event the window holds and their field names (never values), so a column of "-" names the
missing field. The lines carry no user, device, token or address; anything that does not match the
exact line shape is counted and never printed.

  python3 -I scripts/cmux-next/device-hub-logs.py --from 2026-11-22T08:40:00Z --minutes 10 < token
  python3 -I scripts/cmux-next/device-hub-logs.py --events dump.json      # offline: a saved query result

stdin: one line, a Cloudflare API token that may read Workers observability. Never printed.
"""
import argparse
import collections
import datetime
import json
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

ACCOUNT = "0c1675e0def6de1ab3a50a4e17dc5656"
SERVICES = {"prod": "cmux-device-hub", "dev": "cmux-device-hub-dev"}
PAGES = 50
PAGE = 1000
MAX_MINUTES = 60

ENTITLEMENT = re.compile(r"^relay entitlement: (paid|free|error)(?: \(([a-z0-9' ]{1,40})\))?$")
MINT = re.compile(r"^relay mint: (platform failed|local failed|none) \(([A-Za-z0-9_ .:'-]{1,80})\)$")
LINE = re.compile(f"{ENTITLEMENT.pattern}|{MINT.pattern}")
PATH = re.compile(r"^/[A-Za-z0-9/_.-]{0,80}$")
OUTCOME = re.compile(r"^[a-zA-Z]{1,30}$")
COLO = re.compile(r"^[A-Z]{3,4}$")
METHOD = re.compile(r"^[A-Z]{3,7}$")
ENTRY = re.compile(r"^[A-Za-z][A-Za-z0-9_]{0,40}$")
# A path segment that names one thing (a uuid, a hex or base64url id, a number) prints as :id, so a route
# table never carries a device, session or user id.
ID_SEGMENT = re.compile(r"^(?=.*[0-9])[A-Za-z0-9_-]{6,}$|^[0-9]+$")


def dig(o, *path):
    for k in path:
        if not isinstance(o, dict):
            return None
        o = o.get(k)
    return o


def messages(event):
    """Every message string an event carries (metadata message and source)."""
    out = []
    for v in (dig(event, "$metadata", "message"), dig(event, "source", "message"), dig(event, "source")):
        if isinstance(v, str):
            out.append(v.strip())
        elif isinstance(v, list):
            out.extend(x.strip() for x in v if isinstance(x, str))
    return out


def safe(rx, v):
    return v if isinstance(v, str) and rx.match(v) else "-"


def row_of(event):
    """(time, line, path, outcome, colo) of one entitlement or mint line, validated; else None."""
    line = next((m for m in messages(event) if LINE.match(m)), None)
    if not line:
        return None
    ts = dig(event, "timestamp")
    when = (datetime.datetime.fromtimestamp(ts / 1000, datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z"
            if isinstance(ts, (int, float)) else "-")
    url = dig(event, "$workers", "event", "request", "url") or dig(event, "$metadata", "url")
    path = urllib.parse.urlsplit(url).path if isinstance(url, str) else None
    outcome = dig(event, "$workers", "outcome")
    colo = dig(event, "$workers", "event", "request", "cf", "colo") or dig(event, "$metadata", "coloCode")
    return when, line, safe(PATH, path), safe(OUTCOME, outcome), safe(COLO, colo)


def route(path):
    """A request path with every id segment replaced by :id, validated; else '-'."""
    if not isinstance(path, str) or not PATH.match(path):
        return "-"
    return "/".join(":id" if ID_SEGMENT.match(seg) else seg for seg in path.split("/"))


def num(v):
    return v if isinstance(v, (int, float)) and not isinstance(v, bool) and v >= 0 else None


def request_of(event):
    """(entrypoint, method, route, status, outcome, wall ms, cpu ms) of one request invocation; else None.

    Each fetch the hub serves (the Worker and its Durable Objects) writes one invocation event. A socket open
    that never answers its 101 shows here as a slow or failed /v1/user/ws row; a saturated User DO as wall time
    far above CPU time on every route it serves.
    """
    url = dig(event, "$workers", "event", "request", "url")
    if not isinstance(url, str) or dig(event, "$workers", "eventType") not in (None, "fetch"):
        return None
    status = dig(event, "$workers", "event", "response", "status")
    return (safe(ENTRY, dig(event, "$workers", "entrypoint") or dig(event, "$workers", "scriptName")),
            safe(METHOD, dig(event, "$workers", "event", "request", "method")),
            route(urllib.parse.urlsplit(url).path),
            str(status) if isinstance(status, int) and 100 <= status < 600 else "-",
            safe(OUTCOME, dig(event, "$workers", "outcome")),
            num(dig(event, "$workers", "wallTimeMs")),
            num(dig(event, "$workers", "cpuTimeMs")))


def pct(xs, q):
    xs = sorted(x for x in xs if x is not None)
    if not xs:
        return "-"
    return f"{xs[min(len(xs) - 1, int(q * len(xs)))]:.0f}"


def request_table(events):
    groups = collections.defaultdict(list)
    for r in filter(None, map(request_of, events)):
        groups[r[:5]].append(r[5:])
    lines = ["| entrypoint | method | route | status | outcome | n | wall p50 / p95 / max ms | cpu p50 / p95 ms |", "|---|---|---|---|---|---|---|---|"]
    for key, vals in sorted(groups.items(), key=lambda kv: -len(kv[1]))[:60]:
        wall = [v[0] for v in vals]
        cpu = [v[1] for v in vals]
        lines.append("| " + " | ".join(key) + f" | {len(vals)} | {pct(wall, .5)} / {pct(wall, .95)} / {pct(wall, 1)} | {pct(cpu, .5)} / {pct(cpu, .95)} |")
    return sum(len(v) for v in groups.values()), lines


SOCKET_OPEN = re.compile(r"^device-hub: socket open (?:(\d{3})|(failed)) in (\d{1,7}) ms$")
SOCKET_ACCEPTED = re.compile(r"^device-hub: socket accepted in (\d{1,7}) ms \((\d{1,6}) sockets\)$")


def socket_table(events):
    """The hub's own socket-open lines (src/index.ts, src/userDo.ts): how many opens reached it and how long each took.

    Invocation logs are off, so these lines are the only trace of an open. An app that timed out (15 s) with no
    line in its window never reached the hub; a line near 15000 ms means the hub was slow."""
    opens = collections.defaultdict(list)
    accepted, sockets = [], []
    for e in events:
        for m in messages(e):
            if o := SOCKET_OPEN.match(m):
                opens[o.group(1) or "failed"].append(int(o.group(3)))
            elif a := SOCKET_ACCEPTED.match(m):
                accepted.append(int(a.group(1)))
                sockets.append(int(a.group(2)))
    lines = ["| line | answer | n | ms p50 / p95 / max | sockets p50 / max |", "|---|---|---|---|---|"]
    for status, ms in sorted(opens.items()):
        lines.append(f"| socket open (Worker) | {status} | {len(ms)} | {pct(ms, 0.5)} / {pct(ms, 0.95)} / {max(ms)} | - |")
    if accepted:
        lines.append(f"| socket accepted (User DO) | 101 | {len(accepted)} | {pct(accepted, 0.5)} / {pct(accepted, 0.95)} / {max(accepted)} | {pct(sockets, 0.5)} / {max(sockets)} |")
    return lines


KEY = re.compile(r"^[$A-Za-z_][A-Za-z0-9_]{0,40}$")
KIND = re.compile(r"^[A-Za-z][A-Za-z0-9_-]{0,40}$")


def key_paths(v, prefix, depth):
    """Key names under one $workers/$metadata subtree (names only, never values; id-like keys dropped)."""
    if not isinstance(v, dict) or depth == 0:
        return {prefix}
    out = set()
    for k, sub in v.items():
        if isinstance(k, str) and KEY.match(k) and not ID_SEGMENT.match(k):
            out |= key_paths(sub, f"{prefix}.{k}", depth - 1)
    return out or {prefix}


def shape_table(events):
    """Which kinds of event the window holds and which fields each carries, so a table of '-' names its cause."""
    kinds = collections.Counter()
    fields = collections.defaultdict(collections.Counter)
    for e in events:
        kind = (safe(KIND, dig(e, "$metadata", "type")), safe(KIND, dig(e, "$workers", "eventType")))
        kinds[kind] += 1
        for top in ("$workers", "$metadata"):
            for path in key_paths(dig(e, top), top, 4):
                fields[kind][path] += 1
    lines = ["| $metadata.type | $workers.eventType | n | fields (count) |", "|---|---|---|---|"]
    for kind, n in kinds.most_common(12):
        lines.append(f"| {kind[0]} | {kind[1]} | {n} | " + ", ".join(f"{p} ({c})" for p, c in sorted(fields[kind].items())[:80]) + " |")
    return lines


def query(token, service, frm, to, offset=None):
    body = {"queryId": f"device-hub-logs-{int(time.time())}", "timeframe": {"from": frm, "to": to}, "view": "events", "limit": PAGE,
            "parameters": {"filters": [{"key": "$metadata.service", "operation": "eq", "type": "string", "value": service}]}}
    if offset:
        body["offset"] = offset
    req = urllib.request.Request(f"https://api.cloudflare.com/client/v4/accounts/{ACCOUNT}/workers/observability/telemetry/query",
                                 data=json.dumps(body).encode(), method="POST",
                                 headers={"authorization": f"Bearer {token}", "content-type": "application/json", "user-agent": "cmux-device-hub-logs/1"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            return json.load(r)
    except urllib.error.HTTPError as e:
        sys.exit(f"telemetry query refused: HTTP {e.code}")


def fetch(token, service, frm, to):
    events, offset = [], None
    for _ in range(PAGES):
        got = dig(query(token, service, frm, to, offset), "result", "events", "events") or []
        events += got
        if len(got) < PAGE:
            return events, True
        offset = dig(got[-1], "$metadata", "id")
        if not offset:
            return events, True
    return events, False


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    ap.add_argument("--from", dest="frm", help="UTC start, e.g. 2026-11-22T08:40:00Z (default: --minutes ago)")
    ap.add_argument("--minutes", type=int, default=30)
    ap.add_argument("--env", choices=sorted(SERVICES), default="prod")
    ap.add_argument("--events", default="", help="read a saved telemetry query result (or a JSON list of events)")
    args = ap.parse_args(argv)
    minutes = max(1, min(MAX_MINUTES, args.minutes))
    complete = True
    if args.events:
        with open(args.events) as f:
            data = json.load(f)
        events = data if isinstance(data, list) else (dig(data, "result", "events", "events") or [])
        window = "file"
    else:
        if args.frm:
            start = datetime.datetime.strptime(args.frm, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=datetime.timezone.utc)
        else:
            start = datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(minutes=minutes)
        frm = int(start.timestamp() * 1000)
        to = frm + minutes * 60_000
        token = sys.stdin.readline().strip()
        if not token:
            sys.exit("stdin: a Cloudflare API token is required")
        events, complete = fetch(token, SERVICES[args.env], frm, to)
        window = f"{start.strftime('%Y-%m-%dT%H:%M:%SZ')} +{minutes}m"
    rows = sorted(r for r in map(row_of, events) if r)
    counts = collections.Counter(r[1] for r in rows)
    print(json.dumps({"window": window, "env": args.env, "events": len(events), "entitlement_lines": sum(1 for r in rows if ENTITLEMENT.match(r[1])),
                      "mint_lines": sum(1 for r in rows if MINT.match(r[1])), "complete": complete}))
    print("| time (UTC) | line | path | outcome | colo |")
    print("|---|---|---|---|---|")
    for r in rows:
        print("| " + " | ".join(r) + " |")
    print()
    for line, n in counts.most_common():
        print(f"{n}\t{line}")
    n, table = request_table(events)
    print()
    print(f"Requests by route ({n} events with a request; a console line counts too; ids shown as :id):")
    print()
    print("\n".join(table))
    print()
    print("Socket opens (the hub's own timing lines; none in a window where an app timed out = it never reached the hub):")
    print()
    print("\n".join(socket_table(events)))
    print()
    print("Event shapes (field names only; a '-' column above means its field is missing here):")
    print()
    print("\n".join(shape_table(events)))
    return 0


if __name__ == "__main__":
    sys.exit(main())
