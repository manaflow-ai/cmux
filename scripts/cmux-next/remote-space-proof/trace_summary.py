#!/usr/bin/env python3
"""The link trace of one remote-space-ssh-live.py run, from the files it left in its --out folder.

    python3 trace_summary.py OUT [--json]

Reads app-unified.log (the app's daemon lines), steps.jsonl (the rig's link events), carrier-client.log (the client
log of each `remote connect` carrier the run saw), host-client.log (the host's client log: the forward audit lines)
and host-binary.txt (the host's cmux-tui: its version and the splice commands it knows). Prints:

  late replies   per command: how many, the quiet timeout, the seconds from the send to the reply, how many came while
                 the whole connection moved no byte (silent >= quiet), and the last link event before each send.
  lane waits     each "a mux lane send has waited" and "a slow mux lane send ended" line of a carrier, by lane.
  forward path   the run's forward audit lines on the host: the old forward (`loopback-open` on mux-control) carries
                 every stream of a link on one daemon client; a splice opens one daemon client per stream. And which
                 splice commands the host binary knows.
"""

from __future__ import annotations

import calendar
import json
import os
import re
import statistics
import sys
import time
from collections import Counter, defaultdict

APP_LINE = re.compile(r"^(\d{4}-\d\d-\d\d \d\d:\d\d:\d\d\.\d+) \S+\s+[^\[]*\[(\d+):")
TIMED_OUT = re.compile(r"request timed out cmd=(\S+) id=(\d+) quiet=([\d.]+) seconds pending=(\d+) silent=([\d.]+) seconds")
LATE = re.compile(r"late reply cmd=(\S+) id=(\d+) ok=(\w+)")
LANE_WAIT = re.compile(r"a mux lane send has waited (\d+) ms|a slow mux lane send ended")
LANE_FIELD = re.compile(r"lane[=:]\s*([A-Za-z]+)")
AUDIT = re.compile(r"^(\S+Z) .*loopback-forward client=(\d+) stream=(\d+) target=(\S+) outcome=(\S+) up=(\d+) down=(\d+) ms=(\d+)")
LINK_WINDOW = 30.0  # a late reply whose send came this soon after a link event is counted with that event


def app_time(stamp: str) -> float:
    whole, _, frac = stamp.partition(".")
    return time.mktime(time.strptime(whole, "%Y-%m-%d %H:%M:%S")) + float("0." + (frac or "0"))


def utc_time(stamp: str) -> float:
    return calendar.timegm(time.strptime(stamp.rstrip("Z").split(".")[0], "%Y-%m-%dT%H:%M:%S"))


def read(path: str) -> str:
    try:
        with open(path, errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def late_replies(out: str, events: list[tuple[float, str]]) -> dict:
    pending: dict[tuple[str, str, str], tuple[float, float, int, float]] = {}
    rows = []
    for line in read(os.path.join(out, "app-unified.log")).splitlines():
        head = APP_LINE.match(line)
        if not head:
            continue
        at, pid = app_time(head.group(1)), head.group(2)
        timed = TIMED_OUT.search(line)
        if timed:
            cmd, rid, quiet, waiting, silent = timed.groups()
            pending[(pid, rid, cmd)] = (at, float(quiet), int(waiting), float(silent))
            continue
        late = LATE.search(line)
        if not late:
            continue
        cmd, rid, ok = late.groups()
        timed_at, quiet, waiting, silent = pending.pop((pid, rid, cmd), (None, None, None, None))
        sent = timed_at - quiet if timed_at is not None else None
        before = [(t, kind) for t, kind in events if sent is not None and t <= sent]
        last = before[-1] if before else None
        rows.append({"cmd": cmd, "pid": pid, "id": rid, "ok": ok == "true", "quiet": quiet, "pending": waiting,
                     "silent_whole_connection": silent is not None and quiet is not None and silent >= quiet,
                     "reply_after_s": round(at - sent, 3) if sent is not None else None,
                     "last_link_event": last[1] if last else None,
                     "since_link_event_s": round(sent - last[0], 1) if last else None})
    by_cmd: dict[str, dict] = {}
    for cmd, count in Counter(r["cmd"] for r in rows).most_common():
        mine = [r for r in rows if r["cmd"] == cmd]
        after = [r["reply_after_s"] for r in mine if r["reply_after_s"] is not None]
        near = Counter(r["last_link_event"] for r in mine
                       if r["since_link_event_s"] is not None and r["since_link_event_s"] <= LINK_WINDOW)
        by_cmd[cmd] = {"count": count, "quiet_s": sorted({r["quiet"] for r in mine if r["quiet"] is not None}),
                       "reply_after_s": {"median": round(statistics.median(after), 2), "max": round(max(after), 2)} if after else None,
                       "silent_whole_connection": sum(r["silent_whole_connection"] for r in mine),
                       "within_30s_of_link_event": dict(near), "not_near_a_link_event": count - sum(near.values())}
    return {"total": len(rows), "by_cmd": by_cmd, "rows": rows}


def lane_waits(out: str) -> dict:
    text = read(os.path.join(out, "carrier-client.log"))
    hits = [line for line in text.splitlines() if LANE_WAIT.search(line)]
    lanes = Counter((LANE_FIELD.search(line).group(1) if LANE_FIELD.search(line) else "?",
                     "waited" if "has waited" in line else "ended") for line in hits)
    return {"carrier_log_lines": len(text.splitlines()), "carrier_log_found": bool(text),
            "lines": hits[:40], "by_lane": {f"{lane} {what}": n for (lane, what), n in lanes.items()}}


def forward_path(out: str, start: float) -> dict:
    streams: dict[str, set] = defaultdict(set)
    records = []
    for line in read(os.path.join(out, "host-client.log")).splitlines():
        m = AUDIT.match(line)
        if not m or utc_time(m.group(1)) < start - 5:
            continue
        stamp, client, stream, target, outcome, up, down, ms = m.groups()
        streams[client].add(stream)
        records.append({"at": stamp, "client": client, "stream": stream, "outcome": outcome, "down": int(down), "ms": int(ms)})
    shared = {c: len(s) for c, s in streams.items() if len(s) > 1}
    binary = read(os.path.join(out, "host-binary.txt"))
    knows = sorted(set(re.findall(r"loopback-splice(?:-v2)?\b", binary)))
    path = ("no forward ran" if not records else
            "old forward (loopback-open on mux-control): streams share a daemon client" if shared else
            "splice (one daemon client per stream)")
    return {"path": path, "audit_lines": len(records), "clients": len(streams), "clients_with_many_streams": shared,
            "host_binary_knows": knows, "host_binary": binary.strip()[:400],
            "big_downloads": [r for r in records if r["down"] >= 1 << 20]}


def summarize(out: str) -> dict:
    events, start = [], None
    for line in read(os.path.join(out, "steps.jsonl")).splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        start = row.get("t") if start is None else start
        if "link_event" in row:
            events.append((row["t"], row["link_event"] + (f" {row['label']}" if row.get("label") else "")))
    return {"late_replies": late_replies(out, events), "lane_waits": lane_waits(out),
            "forward": forward_path(out, start or 0.0), "link_events": len(events)}


def report(summary: dict) -> list[str]:
    late, lanes, fwd = summary["late_replies"], summary["lane_waits"], summary["forward"]
    lines = [f"TRACE late replies {late['total']}: " + ", ".join(f"{c} {v['count']}" for c, v in late["by_cmd"].items())]
    for cmd, v in late["by_cmd"].items():
        lines.append(f"TRACE   {cmd}: quiet {v['quiet_s']} s, reply after {v['reply_after_s']}, whole connection silent "
                     f"{v['silent_whole_connection']}, within 30 s of a link event {v['within_30s_of_link_event']}, "
                     f"not near one {v['not_near_a_link_event']}")
    lines.append(f"TRACE lane waits: {lanes['by_lane'] or 'none'} (carrier log lines {lanes['carrier_log_lines']}"
                 f"{'' if lanes['carrier_log_found'] else ', no carrier log found'})")
    lines.append(f"TRACE forward path: {fwd['path']}; audit lines {fwd['audit_lines']} on {fwd['clients']} clients; "
                 f"host binary knows {fwd['host_binary_knows'] or 'no splice command'}")
    lines.append(f"TRACE link events {summary['link_events']}")
    return lines


if __name__ == "__main__":
    folder = sys.argv[1]
    result = summarize(folder)
    if "--json" in sys.argv:
        print(json.dumps(result, indent=1, default=str))
    else:
        print("\n".join(report(result)))
