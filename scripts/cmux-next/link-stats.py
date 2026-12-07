#!/usr/bin/env python3
"""Phone-to-Mac link paths and their RTT, loss and setup time, from the mobile Worker's Workers Logs.

Each phone sends a `link_stat` frame on its signaling socket (cmux-next-ios/PROTOCOL.md "Link stats"); its
hub writes one `{"event":"link_stat",...}` log line with where the phone entered Cloudflare (ingressColo,
country, continent) and where its hub runs (hubColo). This reads one UTC window of those lines and prints,
per (transport, path, continent, country, hub colo) and per path overall:

- stats: lines in the group; links: first stats (one per link that came up); share: the group's share of
  all stats (each up link sends one a minute, so this is about its share of link time);
- rtt p50/p95/p99: percentiles of the per-stat median RTT, weighted by its sample count; tail p95: the p95
  of the per-stat p95;
- loss: lost pings / pings sent;
- setup p50/p95: ms from connect to the first pong, over first stats.

What a transport change should move (PROTOCOL.md "Link stats", "What a build changed") prints with --by:

- --by sha|app|cfg|lib: one row per (that value, transport, path) with keystroke echo on a quiet stream, the
  input lane's round trip, the main stream's round trip while it carries a transfer (busy rtt), the wait after
  a path change (moved), the app's probes (late, answered on the input lane, lost), the rate of uploads the
  link held back, peak rates, loss repair turn-ons, links that dropped, and closes with a transfer in flight
  or after a failed probe;
- --before A --after B (with --by): the two values side by side, per path and over all paths, each number
  with a verdict: better, worse, no change (the difference is under a tenth of the before value or under the
  number's floor), or too few (fewer than --min-samples on either side). The verdict is a reading aid over
  one window, not a significance test: two builds on different networks differ for that reason too, which is
  why the rows are per path.

A direct link whose route is the Mac's NAT-mapped endpoint (PCP, NAT-PMP or UPnP-IGD; PROTOCOL.md "Mapped
endpoints") counts as path `direct-mapped`, so its share of direct links shows.

The lines carry no user, device or address; still, rows are per continent unless --by-country, and a group
fewer than --min-group links came up in folds its country (then its continent) into "*" and prints no row
of its own, so the output never singles out one person's location. The same holds for --by: a build, version
or configuration fewer than --min-group links came up on folds into "*", and a comparison with such a side
prints no numbers, so a build only one person runs is never read alone.

  python3 -I scripts/cmux-next/link-stats.py --from 2026-11-21T00:00:00Z --minutes 1440 < token
  python3 -I scripts/cmux-next/link-stats.py --events dump.json      # offline: a saved query result
  python3 -I scripts/cmux-next/link-stats.py --minutes 4320 --by sha --before 0193498fd850 --after 1d31410dac94 < token

stdin: one line, a Cloudflare API token that may read Workers observability. Never printed.
"""
import argparse
import datetime
import json
import re
import sys
import time
import urllib.error
import urllib.request

ACCOUNT = "0c1675e0def6de1ab3a50a4e17dc5656"
SERVICES = {"prod": "cmux-mobile-api-prod", "dev": "cmux-mobile-api-dev"}
PAGES = 50
PAGE = 1000
MAX_MINUTES = 7 * 1440

# The words the Worker logs (cmux-next-ios/backend/src/team-hub.ts `linkStatLine`).
TRANSPORTS = {"wireguard", "webrtc", "tailnet"}
PATHS = {"direct", "turn", "turn-tls", "hop", "https-relay", "none"}
REASONS = {"first", "periodic", "path", "end"}
ENDS = {"app", "keepalive", "transport", "other"}
CONFIGS = {"AppStore", "Beta", "TestFlight", "Production", "Debug"}
# What --by may group on, each a fixed shape (`linkStatLine` logs no other).
BY = {
    "sha": re.compile(r"[0-9a-f]{7,12}"),
    "app": re.compile(r"[0-9A-Za-z.-]{1,16}\+[0-9A-Za-z.-]{1,12}"),
    "cfg": re.compile("|".join(sorted(CONFIGS))),
    "lib": re.compile(r"[0-9A-Za-z.+-]{1,32}"),
}
MAX_KIB = 10 * 1024 * 1024


def dig(o, *path):
    for k in path:
        if not isinstance(o, dict):
            return None
        o = o.get(k)
    return o


def num(v, hi=600_000):
    if isinstance(v, bool) or not isinstance(v, (int, float)) or v != v or v < 0:
        return None
    return min(v, hi)


def code(v):
    return v if isinstance(v, str) and 1 < len(v) <= 4 and v.isalnum() and v.isupper() else None


def shaped(v, key):
    return v if isinstance(v, str) and BY[key].fullmatch(v) else None


def stat_of(event):
    """The link_stat line of one telemetry event (parsed `source`, or the message JSON), validated; else None."""
    for cand in (dig(event, "source"), dig(event, "$metadata", "message"), dig(event, "message")):
        j = cand
        if isinstance(cand, str):
            try:
                j = json.loads(cand)
            except ValueError:
                continue
        if not isinstance(j, dict) or j.get("event") != "link_stat":
            continue
        if j.get("transport") not in TRANSPORTS or j.get("path") not in PATHS or j.get("reason") not in REASONS:
            return None
        pings, lost = num(j.get("pings"), 100_000), num(j.get("lost"), 100_000)
        if pings is None or lost is None:
            return None
        path = "direct-mapped" if j["path"] == "direct" and j.get("portmapUsed") is True else j["path"]
        return {
            "transport": j["transport"], "path": path, "reason": j["reason"], "pings": pings, "lost": lost,
            "rttN": num(j.get("rttN"), 100_000) or 0, "rttP50": num(j.get("rttP50")), "rttP95": num(j.get("rttP95")),
            "setupMs": num(j.get("setupMs")) if j["reason"] == "first" or "marks" in j else None,
            "continent": code(j.get("continent")) or "?", "country": code(j.get("country")) or "?",
            "hubColo": code(j.get("hubColo")) or "?",
            # Keystroke round trips (PROTOCOL.md "Link stats", `echo`, `ack`): absent with no key typed.
            **{f"{k}{f}": num(j.get(f"{k}{f}"), 100_000 if f == "N" else 600_000)
               for k in ("echo", "ack") for f in ("N", "P50", "P95", "P99")},
            "spikeCount": num(j.get("spikeCount"), 100_000) or 0,
            # What a build changed (PROTOCOL.md "Link stats"): absent from an older phone, or with nothing to say.
            **{key: shaped(j.get(key), key) for key in BY},
            **{f"{k}{f}": num(j.get(f"{k}{f}"), 100_000 if f == "N" else 600_000)
               for k in ("busyRtt", "moved") for f in ("N", "P50", "P95", "Max")},
            **{f"probes{f}": num(j.get(f"probes{f}"), 100_000) for f in ("N", "Late", "Lane", "Lost")},
            "repairOn": num(j.get("repairOn"), 100_000), "repairRebuilt": num(j.get("repairRebuilt"), 100_000),
            "heldMs": num(j.get("heldMs")), "heldKib": num(j.get("heldKib"), MAX_KIB),
            "upPeakKib": num(j.get("upPeakKib"), MAX_KIB), "downPeakKib": num(j.get("downPeakKib"), MAX_KIB),
            "end": j.get("end") if j["reason"] == "end" and j.get("end") in ENDS else None,
            "endBusy": j.get("endBusy") if j["reason"] == "end" and isinstance(j.get("endBusy"), bool) else None,
            "endProbe": j.get("endProbe") if j["reason"] == "end" and isinstance(j.get("endProbe"), bool) else None,
        }
    return None


def percentile(pairs, p):
    """Weighted nearest-rank percentile of (value, weight) pairs; None when empty."""
    pairs = sorted((v, w) for v, w in pairs if v is not None and w > 0)
    total = sum(w for _, w in pairs)
    if not total:
        return None
    need, seen = total * p / 100, 0
    for v, w in pairs:
        seen += w
        if seen >= need:
            return v
    return pairs[-1][0]


def summarize(stats, total):
    rtt = [(s["rttP50"], s["rttN"]) for s in stats if s["rttN"]]
    tail = [(s["rttP95"], 1) for s in stats if s["rttN"]]
    setup = [(s["setupMs"], 1) for s in stats if s["setupMs"] is not None]
    pings = sum(s["pings"] for s in stats)
    out = {
        "stats": len(stats), "links": sum(1 for s in stats if s["reason"] == "first"),
        "share": round(len(stats) / total, 4) if total else 0.0,
        "rtt_p50": percentile(rtt, 50), "rtt_p95": percentile(rtt, 95), "rtt_p99": percentile(rtt, 99),
        "rtt_tail_p95": percentile(tail, 95),
        "loss": round(sum(s["lost"] for s in stats) / pings, 4) if pings else None,
        "setup_p50": percentile(setup, 50), "setup_p95": percentile(setup, 95),
    }
    keys = sum(s["echoN"] or 0 for s in stats)
    for k in ("echo", "ack"):
        # A window's p50 weighted by its keys; its p99 once per window (each window's own tail).
        out[f"{k}_p50"] = percentile([(s[f"{k}P50"], s[f"{k}N"]) for s in stats if s[f"{k}N"]], 50)
        out[f"{k}_tail_p99"] = percentile([(s[f"{k}P99"], 1) for s in stats if s[f"{k}N"]], 99)
    out["keys"] = keys
    out["spikes_per_1k_keys"] = round(1000 * sum(s["spikeCount"] for s in stats) / keys, 1) if keys else None
    return out


def fold(stats, min_group):
    """Fold the country, then the continent, of each group that fewer than min_group links came up in.

    A group is (transport, path, continent, country, hub colo); its size is its first stats (links), not its
    lines, since one long link writes a line a minute."""
    def key(s):
        return (s["transport"], s["path"], s["continent"], s["country"], s["hubColo"])

    def small(rows):
        links = {}
        for s in rows:
            links[key(s)] = links.get(key(s), 0) + (s["reason"] == "first")
        return lambda s: links[key(s)] < min_group

    under = small(stats)
    out = [{**s, "country": "*"} if under(s) else s for s in stats]
    under = small(out)
    return [{**s, "continent": "*"} if under(s) else s for s in out]


def aggregate(stats, min_group=5, by_country=False):
    """Rows per (transport, path) overall, then per (transport, path, continent[, country], hub colo)."""
    if not by_country:
        stats = [{**s, "country": "*"} for s in stats]
    stats = fold(stats, min_group)
    total = len(stats)
    groups, paths = {}, {}
    for s in stats:
        groups.setdefault((s["transport"], s["path"], s["continent"], s["country"], s["hubColo"]), []).append(s)
        paths.setdefault((s["transport"], s["path"]), []).append(s)
    rows = []
    for (transport, path), members in sorted(paths.items()):
        rows.append({"transport": transport, "path": path, "continent": "all", "country": "all", "hubColo": "all",
                     **summarize(members, total)})
    for (transport, path, continent, country, hub), members in sorted(groups.items()):
        if sum(1 for s in members if s["reason"] == "first") < min_group:
            continue
        rows.append({"transport": transport, "path": path, "continent": continent, "country": country, "hubColo": hub,
                     **summarize(members, total)})
    return rows


# What a build changed: name, unit, which way is better (-1 lower, 1 higher, 0 neither: shown, no verdict), and
# the smallest difference that counts (in the unit; a tenth of the before value when that is more).
METRICS = [
    ("rtt_p50", "ms", -1, 5), ("loss", "share", -1, 0.005), ("setup_p50", "ms", -1, 50),
    ("echo_p50", "ms", -1, 5), ("echo_p95", "ms", -1, 10), ("ack_p50", "ms", -1, 5), ("ack_p95", "ms", -1, 10),
    ("busy_rtt_p50", "ms", -1, 10), ("busy_rtt_p95", "ms", -1, 25),
    ("moved_p50", "ms", -1, 25), ("moved_max", "ms", -1, 50),
    ("probe_late", "share", -1, 0.01), ("probe_lane", "share", 0, 0), ("probe_lost", "share", -1, 0.005),
    ("held_kibps", "KiB/s", 1, 16), ("up_peak_kib", "KiB/s", 0, 0), ("down_peak_kib", "KiB/s", 0, 0),
    ("repair_on_per_100", "per 100 links", 0, 0), ("drops_per_100", "per 100 links", -1, 2),
    ("end_busy", "share", -1, 0.02), ("end_probe", "share", -1, 0.02),
]


def measure(stats):
    """Each METRICS number over `stats` as (value, samples); the value is None with no sample.

    Timings: the windows' medians weighted by their samples, and the 95th of the windows' own tails. Rates:
    summed counts. `held_kibps`: KiB the main stream took while its outbox was backed up, over that time.
    `drops_per_100`: links that closed for a reason other than the app, per 100 that came up. `end_busy` and
    `end_probe`: of the closes that say, the share with a transfer in flight, and after a failed probe."""
    def timing(prefix, tail):
        windows = [s for s in stats if s.get(f"{prefix}N")]
        n = sum(s[f"{prefix}N"] for s in windows)
        return ((percentile([(s[f"{prefix}P50"], s[f"{prefix}N"]) for s in windows], 50), n),
                (percentile([(s[tail], 1) for s in windows], 95), n))

    def share(part, whole):
        return (round(part / whole, 4) if whole else None, whole)

    out = {}
    out["rtt_p50"], _ = timing("rtt", "rttP95")
    pings = sum(s["pings"] for s in stats)
    out["loss"] = share(sum(s["lost"] for s in stats), pings)
    setup = [(s["setupMs"], 1) for s in stats if s["setupMs"] is not None]
    out["setup_p50"] = (percentile(setup, 50), len(setup))
    out["echo_p50"], out["echo_p95"] = timing("echo", "echoP95")
    out["ack_p50"], out["ack_p95"] = timing("ack", "ackP95")
    out["busy_rtt_p50"], out["busy_rtt_p95"] = timing("busyRtt", "busyRttP95")
    out["moved_p50"], out["moved_max"] = timing("moved", "movedMax")
    probes = sum(s["probesN"] or 0 for s in stats)
    for name, field in (("probe_late", "probesLate"), ("probe_lane", "probesLane"), ("probe_lost", "probesLost")):
        out[name] = share(sum(s[field] or 0 for s in stats if s["probesN"]), probes)
    held = [s for s in stats if s["heldMs"] and s["heldKib"] is not None]
    held_ms = sum(s["heldMs"] for s in held)
    out["held_kibps"] = (round(1000 * sum(s["heldKib"] for s in held) / held_ms) if held_ms else None, len(held))
    for name, field in (("up_peak_kib", "upPeakKib"), ("down_peak_kib", "downPeakKib")):
        peaks = [(s[field], 1) for s in stats if s[field]]
        out[name] = (percentile(peaks, 50), len(peaks))
    links = sum(1 for s in stats if s["reason"] == "first")
    # Only where some stat of the group names the counter: an older phone's silence is not a zero.
    repairs = [s["repairOn"] for s in stats if s["repairOn"] is not None]
    out["repair_on_per_100"] = (round(100 * sum(repairs) / links, 1) if links and repairs else None, links if repairs else 0)
    out["drops_per_100"] = (round(100 * sum(1 for s in stats if s["end"] and s["end"] != "app") / links, 1) if links else None,
                            links)
    said = [s for s in stats if s["endBusy"] is not None]
    out["end_busy"] = share(sum(1 for s in said if s["endBusy"]), len(said))
    out["end_probe"] = share(sum(1 for s in said if s["endProbe"]), len(said))
    return out


def verdict(before, after, better, floor, min_samples):
    """`better`, `worse` or `no change` for one number of two groups; `too few` under min_samples on either
    side, `-` for a number with no better direction."""
    (was, was_n), (now, now_n) = before, after
    if was is None or now is None or min(was_n, now_n) < min_samples:
        return "too few"
    if not better:
        return "-"
    if abs(now - was) < max(floor, 0.1 * abs(was)):
        return "no change"
    return "better" if (now - was) * better > 0 else "worse"


def links_of(stats):
    return sum(1 for s in stats if s["reason"] == "first")


def by_value(stats, key, min_group):
    """`stats` with `key` folded to "*" where fewer than min_group links came up on that value (or it is absent)."""
    links = {}
    for s in stats:
        links[s[key]] = links.get(s[key], 0) + (s["reason"] == "first")
    return [s if s[key] is not None and links[s[key]] >= min_group else {**s, key: "*"} for s in stats]


def proof_rows(stats, key, min_group=5):
    """One row per (value of `key`, transport, path) that at least min_group links came up in."""
    groups = {}
    for s in by_value(stats, key, min_group):
        groups.setdefault((s[key], s["transport"], s["path"]), []).append(s)
    rows = []
    for (value, transport, path), members in sorted(groups.items()):
        if links_of(members) < min_group:
            continue
        rows.append({key: value, "transport": transport, "path": path, "stats": len(members), "links": links_of(members),
                     **{name: got[0] for name, got in measure(members).items()}})
    return rows


def pick(stats, key, want):
    """The stats whose `key` is `want`; a commit matches by prefix (7 or more digits)."""
    if key == "sha" and len(want) >= 7:
        return [s for s in stats if s[key] and (s[key].startswith(want) or want.startswith(s[key]))]
    return [s for s in stats if s[key] == want]


def compare_rows(stats, key, before, after, min_group=5, min_samples=20):
    """Rows (path, metric, unit, before, after, samples, verdict) for two values of `key`: over all paths,
    then per (transport, path) where both came up at least min_group times. Empty when either side came up
    fewer than min_group times in all."""
    was, now = pick(stats, key, before), pick(stats, key, after)
    if min(links_of(was), links_of(now)) < min_group:
        return []
    scopes = [("all", was, now)]
    for transport, path in sorted({(s["transport"], s["path"]) for s in was} & {(s["transport"], s["path"]) for s in now}):
        a = [s for s in was if (s["transport"], s["path"]) == (transport, path)]
        b = [s for s in now if (s["transport"], s["path"]) == (transport, path)]
        if min(links_of(a), links_of(b)) >= min_group:
            scopes.append((f"{transport} {path}", a, b))
    rows = []
    for scope, a, b in scopes:
        ma, mb = measure(a), measure(b)
        for name, unit, better, floor in METRICS:
            if ma[name][0] is None and mb[name][0] is None:
                continue
            rows.append({"path": scope, "metric": name, "unit": unit, "before": ma[name][0], "after": mb[name][0],
                         "samples": f"{ma[name][1]} / {mb[name][1]}",
                         "verdict": verdict(ma[name], mb[name], better, floor, min_samples)})
    return rows


COMPARE_COLUMNS = ["path", "metric", "unit", "before", "after", "samples", "verdict"]
SHARES = {"share", "loss", "probe_late", "probe_lane", "probe_lost", "end_busy", "end_probe"}


def table(rows, columns):
    def cell(r, c):
        v = r[c]
        if v is None:
            return "-"
        if isinstance(v, str):
            return v
        return f"{v:.2%}" if c in SHARES or r.get("unit") == "share" else str(round(v, 1) if isinstance(v, float) else v)

    lines = ["| " + " | ".join(columns) + " |", "|" + "---|" * len(columns)]
    for r in rows:
        lines.append("| " + " | ".join(cell(r, c) for c in columns) + " |")
    return "\n".join(lines)


COLUMNS = ["transport", "path", "continent", "country", "hubColo", "stats", "links", "share", "rtt_p50", "rtt_p95",
           "rtt_p99", "rtt_tail_p95", "loss", "setup_p50", "setup_p95",
           "keys", "echo_p50", "echo_tail_p99", "ack_p50", "ack_tail_p99", "spikes_per_1k_keys"]


def render(rows):
    def cell(c, v):
        if v is None:
            return "-"
        return f"{v:.2%}" if c in ("share", "loss") else str(round(v) if isinstance(v, float) else v)

    lines = ["| " + " | ".join(COLUMNS) + " |", "|" + "---|" * len(COLUMNS)]
    for r in rows:
        lines.append("| " + " | ".join(cell(c, r[c]) for c in COLUMNS) + " |")
    return "\n".join(lines)


def query(token, service, frm, to, offset=None):
    body = {"queryId": f"link-stats-{int(time.time())}", "timeframe": {"from": frm, "to": to}, "view": "events", "limit": PAGE,
            "parameters": {"filters": [
                {"key": "$metadata.service", "operation": "eq", "type": "string", "value": service},
                {"key": "event", "operation": "eq", "type": "string", "value": "link_stat"}]}}
    if offset:
        body["offset"] = offset
    req = urllib.request.Request(f"https://api.cloudflare.com/client/v4/accounts/{ACCOUNT}/workers/observability/telemetry/query",
                                 data=json.dumps(body).encode(), method="POST",
                                 headers={"authorization": f"Bearer {token}", "content-type": "application/json", "user-agent": "cmux-link-stats/1"})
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
    ap.add_argument("--from", dest="frm", help="UTC start, e.g. 2026-11-21T00:00:00Z (default: --minutes ago)")
    ap.add_argument("--minutes", type=int, default=60)
    ap.add_argument("--env", choices=sorted(SERVICES), default="prod")
    ap.add_argument("--min-group", type=int, default=5, help="fewest links a printed group may have")
    ap.add_argument("--by-country", action="store_true", help="split continents by country (not for public logs)")
    ap.add_argument("--json", action="store_true", help="print rows as JSON lines instead of a table")
    ap.add_argument("--events", default="", help="read a saved telemetry query result (or a JSON list of events)")
    ap.add_argument("--by", choices=sorted(BY), help="what a build changed, per commit, app version, configuration or library version")
    ap.add_argument("--before", default="", help="with --by and --after: the value to compare from")
    ap.add_argument("--after", default="", help="with --by and --before: the value to compare to")
    ap.add_argument("--min-samples", type=int, default=20, help="fewest samples a compared number needs on each side")
    args = ap.parse_args(argv)
    if bool(args.before) != bool(args.after) or (args.before and not args.by):
        ap.error("--before and --after go together, with --by")
    for value in filter(None, (args.before, args.after)):
        if not BY[args.by].fullmatch(value):
            ap.error(f"{value!r} is not a {args.by}")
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
    stats = [s for s in map(stat_of, events) if s]
    head = {"window": window, "env": args.env, "events": len(events), "link_stats": len(stats), "complete": complete}
    min_group = max(1, args.min_group)
    if args.before:
        head.update({"by": args.by, "before": args.before, "after": args.after})
        rows = compare_rows(stats, args.by, args.before, args.after, min_group, max(1, args.min_samples))
        columns = COMPARE_COLUMNS
        if not rows:
            head["note"] = f"fewer than {min_group} links came up on one side: nothing to compare"
    elif args.by:
        head["by"] = args.by
        rows = proof_rows(stats, args.by, min_group)
        columns = [args.by, "transport", "path", "stats", "links"] + [name for name, *_ in METRICS]
    else:
        rows, columns = aggregate(stats, min_group, args.by_country), None
    print(json.dumps(head))
    if args.json:
        for r in rows:
            print(json.dumps(r))
    elif columns:
        print(table(rows, columns))
    else:
        print(render(rows))
    return 0


if __name__ == "__main__":
    sys.exit(main())
