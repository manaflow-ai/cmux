#!/usr/bin/env python3
"""Inbound-load report for Leo's agent coordinators.  Run: python3 -I scripts/coord_load.py [--hours 24] (RFD 0041; state in $COORD_LOAD_DIR, default ~/.local/state/coord-load)
Source of every number: `acpmux history PEER/NAME --json -n N` (per-turn rows: prompt preview ~120 chars,
startedAt/endedAt ms, wallMs, toAgentMs, firstModelMs, tokens, toolCalls, status).
Trigger/class labels are INFERRED from the truncated prompt preview by keyword rules; timings/tokens are MEASURED.
--reuse reads raw/<name>.json saved by an earlier run instead of calling the hub (no hub load)."""
import argparse, collections, datetime as dt, json, os, re, subprocess, sys, time

HERE = os.environ.get("COORD_LOAD_DIR") or os.path.expanduser("~/.local/state/coord-load")
COORDS = ["cosmic-gray/claude-sr2-coord", "cosmic-gray/claude-sr2-coord-old",
          "cosmic-gray/interim-coord-2", "cosmic-gray/interim-coord"]

def iso(s):
    d = dt.datetime.fromisoformat(s.replace("Z", "+00:00"))
    if d.tzinfo is None: d = d.replace(tzinfo=dt.timezone.utc)
    return int(d.timestamp() * 1000)

def fetch(name, n, timeout, retry_wait):
    for attempt in (1, 2):
        try:
            r = subprocess.run(["acpmux", "history", name, "--json", "-n", str(n)],
                               capture_output=True, text=True, timeout=timeout)
            if r.returncode == 0:
                return json.loads(r.stdout), None
            err = (r.stdout or r.stderr)[:300]
        except Exception as e:
            err = repr(e)[:300]
        if attempt == 1:
            time.sleep(retry_wait)   # one back-off retry only; never loops
    return None, err

# ---------- trigger classification (inferred from preview) ----------
SLUG = r"[A-Za-z0-9][\w./-]*"
def trigger(p):
    """returns (trigger, sender or None)"""
    if re.match(r"^\[notice from acpmux", p):
        if re.search(r"Background (command|task) finished|task-notification", p): return "tool_completion", "acpmux"
        if re.search(r"wake|revive|re-?regist|resum|restart|relaunch|reconnect|hibernat", p, re.I): return "wake_revive", "acpmux"
        return "system_notice", "acpmux"
    if re.search(r"<task-notification|Background command .* finished|Background command finished", p): return "tool_completion", None
    if re.search(r"helper (finished|completed|done)|sub-?agent (finished|completed)|subsession .* (finished|completed)", p, re.I): return "helper_completion", None
    m = re.match(r"^\[message \w+ from ([^ ]+)", p)
    if m: return "agent_message", m.group(1)
    if p.startswith("[inbox]"):
        return "agent_message", "(inbox digest)"
    m = re.match(r"^(\d+) messages? from other agents arrived", p)
    if m: return "agent_message", "(batched msgs)"
    m = re.match(r"^\[notice from ([^\]]+)\]", p)
    if m: return "agent_message", m.group(1)
    m = re.match(r"^\[([^\]]{1,60})\]", p)
    if m: return "agent_message", m.group(1)
    m = re.match(r"^(cosmic-gray/[\w-]+|[\w-]+/[\w-]+) asks", p)
    if m: return "agent_message", m.group(1)
    m = re.match(r"^(" + SLUG + r"?):\s", p)
    if m and ("-" in m.group(1) or "/" in m.group(1)): return "agent_message", m.group(1)
    m = re.match(r"^(\S*-\S*|\S+/\S+)(?: \(([^)]*)\))? (?:on|asks|says|took|is|has|needs|reports|:)", p)
    if m: return "agent_message", m.group(1)
    if re.search(r"wake|revive|re-?regist|you were restarted|session (resumed|restarted)", p[:80], re.I): return "wake_revive", None
    return "unlabeled", None   # Leo typed OR an unattributed agent relay; see report caveat

# ---------- agent-message class (inferred, keyword rules) ----------
PRIV = [  # (kind, regex): action only a coordinator host can do, and the credential/reach it needs
 ("force-claim / claim transfer (github claim reach)", r"force[- ]?claim|re-?claim|claim (it|cmux#|hq#|#)|take over .*claim|release (the )?claim"),
 ("merge override (LAND_JUDGE_OVERRIDE / land override)", r"merge override|LAND_JUDGE_OVERRIDE|override (the )?(merge|land|judge)|land-judge .*(override|refus)|--admin|merge .*(refus|blocked)"),
 ("sessions_new / spawn lane (coordinator spawn)", r"sessions_new|spawn (a )?(new )?(lane|session)|place (the )?\w* ?lane|new lane|start a lane|lane-place"),
 ("cosmic-gray reach (Mac/GUI/hub on cosmic-gray)", r"cosmic-gray (shell|box|reach|host|ssh|GUI|window|app|build)|from cosmic-gray|on cosmic-gray|reach cosmic-gray|reserved.host|hub (restart|repair)"),
 ("air-blue reach (Mac tests/GUI)", r"air-blue"),
 ("gcloud / GCP admin (gcloud creds)", r"gcloud|GCP (project|quota|console)|compute instances|\bIAM\b|service account"),
 ("wrangler / Cloudflare (wrangler token)", r"wrangler|cloudflare|\bworker deploy"),
 ("scaler / runner-pool change (scaler creds)", r"scaler|runner pool|runner-pool|gha-runner|autoscal"),
 ("lane-gh broker / host-gh publish (controller token)", r"lane-gh|host-gh|broker (down|refus|apply)|github token|GH_TOKEN|no github token|\bpush (failed|refused)"),
 ("secret / API key / Slack (Lawrence or Leo credential)", r"ANTHROPIC_API_KEY|api key|credential|secret|slack|\btoken\b|OAuth|keychain"),
 ("nightly / relaunch / promote (host-presence, app)", r"relaunch|nightly (build|promote|cancel)|promote|host-presence"),
 ("fleet-sudo / machine repair (sudo on CI host)", r"fleet-sudo|\bsudo\b|systemd|tailscale|reboot|disk full"),
]
ASK_CUE = r"\b(need|needs|please|can you|could you|cannot|can't|can not|unable|blocked|blocker|refus|asks?|request|would you|ask coord|must be done|only (a )?coordinator|from a coordinator|coordinator (can|host))\b"
ROUTE = r"who (holds|owns|has|is on|took)|whose (lane|pr|claim)|owner of|no recorded owner|which lane|who is (the )?owner|holds the claim|who.s on"
TASTE = r"\bLeo\b.{0,40}(call|taste|decide|prefer|pick|choose|OK|approve)|taste|your call|which (do|would) you prefer|needs? (a )?decision|ask Leo|option [ab]\b"
ERROR = r"\b(error|failed|failure|503|504|404|timed? ?out|timeout|hang|hung|stall|crash|down|unreachable|refused|panic|red\b|flak)"

# An acpmux "[inbox]" notice (cmux acpmux hub/inbox.rs render_read) lists one line per thread, blocker threads first,
# each "- [blocker] N new in LABEL from SENDER". acpmux's own [blocker] tag (class block or question, not a folded
# repeat) is the class, not this file's keywords: 2026-12-02 01:26-03:26Z interim-coord-2 had 6 inbox turns, all
# filed "status/FYI/receipt" here, and 4 of them led with "- [blocker]" (the keyword rules matched "blocker" as an
# ask but found no privileged kind, then fell through to status). The 120-char preview often cuts a notice before
# its first thread line ("Read one whole with inbox_read ..."); that turn's class is not in the preview.
INBOX_THREAD = re.compile(r"(?:^|\s)- (\[blocker\] )?\d+ new in ")

def agent_class(p):
    if p.startswith("[inbox]"):
        m = INBOX_THREAD.search(p)
        if m is None: return "inbox notice, class cut from preview", None
        if m.group(1): return "blocker (acpmux [blocker] tag)", None
        # No tag on the first thread line: no thread in this notice is a blocker (they sort first).
        p = p[m.end():]
    ask = re.search(ASK_CUE, p, re.I)
    if re.search(ROUTE, p, re.I): return "routing/ownership question", None
    if re.search(TASTE, p): return "taste for Leo", None
    if ask:
        for kind, rx in PRIV:
            if re.search(rx, p, re.I): return "privileged-action ask", kind
    if re.search(ERROR, p, re.I): return "error/noise", None
    return "status/FYI/receipt", None

def est_msgs(p, trig):
    """inbound agent messages carried by one turn (inferred from digest wording)"""
    if trig != "agent_message": return 0
    m = re.match(r"^(\d+) messages? from other agents", p)
    if m: return int(m.group(1))
    m = re.match(r"^\[inbox\] New messages from other agents in (\d+) threads?", p)
    if m: return int(m.group(1))
    return 1

def pct(xs, q):
    if not xs: return None
    xs = sorted(xs); k = (len(xs) - 1) * q; f = int(k); c = min(f + 1, len(xs) - 1)
    return round(xs[f] + (xs[c] - xs[f]) * (k - f), 1)

def stats(xs):
    return {"n": len(xs), "p50": pct(xs, .5), "p90": pct(xs, .9), "max": round(max(xs), 1) if xs else None}

def analyse(name, turns, t0, t1):
    rows = [t for t in turns if t0 <= t["startedAt"] <= t1]
    hrs = (t1 - t0) / 3.6e6
    C = collections.Counter(); S = collections.Counter(); A = collections.Counter(); K = collections.Counter()
    ex = collections.defaultdict(list)
    wall = collections.Counter(); tok = collections.Counter(); msgs = 0
    leo_lat = []; leo_q = []; leo_fm = []
    for t in rows:
        p = t.get("prompt") or ""
        trig, snd = trigger(p)
        t["_trig"] = trig
        C[trig] += 1; wall[trig] += t.get("wallMs") or 0; tok[trig] += t.get("tokens") or 0
        if trig == "agent_message":
            S[snd] += 1; msgs += est_msgs(p, trig)
            cls, kind = agent_class(p); A[cls] += 1; t["_cls"] = cls
            if kind: K[kind] += 1; ex[kind].append(p[:160])
        if trig == "unlabeled" and t.get("endedAt"):  # a turn still running has no endedAt
            leo_lat.append((t["endedAt"] - t["startedAt"]) / 1000)
            leo_q.append((t.get("toAgentMs") or 0) / 1000); leo_fm.append((t.get("firstModelMs") or 0) / 1000)
    n = len(rows); W = sum(t.get("wallMs") or 0 for t in rows); T = sum(t.get("tokens") or 0 for t in rows)
    relay = [k for k in C if k != "unlabeled"]
    rn = sum(C[k] for k in relay); rw = sum(wall[k] for k in relay); rt = sum(tok[k] for k in relay)
    pr = lambda a, b: round(100 * a / b, 1) if b else None
    return {
      "coordinator": name, "window_hours": round(hrs, 2), "turns": n, "turns_per_hour": round(n / hrs, 1),
      "inbound_agent_turns_per_hour": round(C["agent_message"] / hrs, 1),
      "inbound_agent_msgs_est": msgs, "inbound_agent_msgs_per_hour_est": round(msgs / hrs, 1),
      "trigger_mix": {k: {"n": C[k], "pct": pr(C[k], n), "wall_pct": pr(wall[k], W), "tokens_pct": pr(tok[k], T)} for k, _ in C.most_common()},
      "agent_class_mix": {k: {"n": v, "pct": pr(v, C["agent_message"])} for k, v in A.most_common()},
      "relay_share": {"turns_pct": pr(rn, n), "wall_pct": pr(rw, W), "tokens_pct": pr(rt, T),
                      "note": "relay = every trigger except 'unlabeled' (Leo-or-unattributed)"},
      "total_wall_hours": round(W / 3.6e6, 2), "total_tokens": T,
      "leo_candidate_turn_latency_s": stats(leo_lat), "leo_candidate_toAgent_s": stats(leo_q),
      "leo_candidate_firstModel_s": stats(leo_fm),
      "top_senders": S.most_common(10),
      "top_privileged_kinds": [{"kind": k, "n": v, "examples": ex[k][:2]} for k, v in K.most_common(10)],
      "unlabeled_samples": [t["prompt"][:140] for t in rows if t["_trig"] == "unlabeled"][:8],
    }

def md(rep, hdr):
    o = [f"# Coordinator inbound load ({hdr})", "",
         "Source: `acpmux history PEER/NAME --json` per-turn rows. MEASURED: counts of turns, timings (wallMs, toAgentMs, firstModelMs), tokens.",
         "INFERRED: every trigger/class label (keyword rules on a ~120-char prompt preview; see coord_load.py), message counts inside digests, and 'Leo-candidate' (= no recognisable prefix; may include unattributed agent relays).", ""]
    o += ["## Headline", "", "| coordinator | turns | turns/h | agent-msg turns/h | est. agent msgs/h | relay % turns | relay % wall | relay % tokens |", "|---|---|---|---|---|---|---|---|"]
    for r in rep:
        if "error" in r: o.append(f"| {r['coordinator']} | no data: {r['error']} |||||||"); continue
        s = r["relay_share"]; o.append(f"| {r['coordinator']} | {r['turns']} | {r['turns_per_hour']} | {r['inbound_agent_turns_per_hour']} | {r['inbound_agent_msgs_per_hour_est']} | {s['turns_pct']} | {s['wall_pct']} | {s['tokens_pct']} |")
    for r in rep:
        if "error" in r: continue
        o += ["", f"## {r['coordinator']}", "", "Trigger mix (inferred label; counts/wall/tokens measured)", "", "| trigger | n | % turns | % wall | % tokens |", "|---|---|---|---|---|"]
        o += [f"| {k} | {v['n']} | {v['pct']} | {v['wall_pct']} | {v['tokens_pct']} |" for k, v in r["trigger_mix"].items()]
        o += ["", "Agent-message class mix (inferred)", "", "| class | n | % of agent turns |", "|---|---|---|"]
        o += [f"| {k} | {v['n']} | {v['pct']} |" for k, v in r["agent_class_mix"].items()]
        L = r["leo_candidate_turn_latency_s"]; Q = r["leo_candidate_toAgent_s"]; F = r["leo_candidate_firstModel_s"]
        o += ["", "Leo-candidate turns (unlabeled; measured timing, inferred attribution), seconds", "", "| metric | n | p50 | p90 | max |", "|---|---|---|---|---|",
              f"| turn wall (arrival to completion) | {L['n']} | {L['p50']} | {L['p90']} | {L['max']} |",
              f"| toAgent (delivery to agent) | {Q['n']} | {Q['p50']} | {Q['p90']} | {Q['max']} |",
              f"| firstModel | {F['n']} | {F['p50']} | {F['p90']} | {F['max']} |",
              "", "Queue wait BEFORE the turn starts is not in the history rows (startedAt is turn start): data gap.",
              "", "Top senders (inferred from prefix)", "", "| sender | turns |", "|---|---|"]
        o += [f"| {s} | {n} |" for s, n in r["top_senders"]]
        o += ["", "Top privileged-action kinds (inferred)", "", "| kind (credential/reach) | n | examples |", "|---|---|---|"]
        o += [f"| {k['kind']} | {k['n']} | " + " <br> ".join(e.replace("|", "/") for e in k["examples"]) + " |" for k in r["top_privileged_kinds"]]
    return "\n".join(o) + "\n"

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--hours", type=float, default=24); ap.add_argument("--since"); ap.add_argument("--until")
    ap.add_argument("--limit", type=int, default=1500, help="turns requested per coordinator")
    ap.add_argument("--coords", nargs="*", default=COORDS); ap.add_argument("--timeout", type=int, default=150)
    ap.add_argument("--reuse", action="store_true", help="use raw/<name>.json, do not call the hub")
    ap.add_argument("--out", default=os.path.join(HERE, "before")); ap.add_argument("--gap", type=int, default=10, help="seconds between hub calls")
    a = ap.parse_args()
    t1 = iso(a.until) if a.until else int(time.time() * 1000)
    t0 = iso(a.since) if a.since else t1 - int(a.hours * 3.6e6)
    os.makedirs(os.path.join(HERE, "raw"), exist_ok=True)
    rep = []; first = True
    for c in a.coords:
        short = c.split("/")[-1]; rawp = os.path.join(HERE, "raw", f"{short}.json")
        data = None; err = None
        if a.reuse and os.path.exists(rawp): data = json.load(open(rawp))
        else:
            if not first: time.sleep(a.gap)
            first = False
            data, err = fetch(c, a.limit, a.timeout, 45)
            if data is not None:
                data["_fetched_at_ms"] = int(time.time() * 1000)
                json.dump(data, open(rawp, "w"))
        if data is None: rep.append({"coordinator": c, "error": err}); print("FAIL", c, err, file=sys.stderr); continue
        turns = data.get("turns", [])
        r = analyse(c, turns, t0, t1)
        if turns and min(t["startedAt"] for t in turns) > t0:
            r["warning"] = f"truncated: oldest fetched turn is newer than window start; raise --limit (got {len(turns)})"
        rep.append(r)
    hdr = f"{dt.datetime.fromtimestamp(t0/1000, dt.timezone.utc):%Y-%m-%d %H:%MZ} to {dt.datetime.fromtimestamp(t1/1000, dt.timezone.utc):%Y-%m-%d %H:%MZ}"
    json.dump({"window_ms": [t0, t1], "window": hdr, "coordinators": rep}, open(a.out + ".json", "w"), indent=1)
    open(a.out + ".md", "w").write(md(rep, hdr)); print("wrote", a.out + ".json", a.out + ".md")

if __name__ == "__main__":
    main()
