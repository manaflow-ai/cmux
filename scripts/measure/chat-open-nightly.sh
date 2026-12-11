#!/usr/bin/env bash
# How long chats take to load in the cmux NEXT NIGHTLY installed on this Mac, and which never do (Leo,
# 2026-11-28: "anyways it mostly just doesnt load"). It reads only: it builds nothing, launches nothing and
# touches no window. On a fleet Mac:
#   cmux-ci run --class light --label measure --target-worker HOST --pin-strict \
#     --script scripts/measure/chat-open-nightly.sh --ref <sha> [--arg=--last=24h] \
#     --artifact artifacts/chat-open-nightly.json --artifact artifacts/chat-open-nightly.md
# What it reads, for the last --last (default 24h) of the unified log:
#   - the Release `chat-open` lines (AgentPaneOpenTiming): one per open, `painted ms=N` or `not loaded in 10s
#     last_step=...`. A NIGHTLY from before them has none, and the script says so.
#   - the loading view's give-up lines, which every NIGHTLY has: "did not report its first paint in sight", with
#     "keeps its loading state" (the page drew nothing: a chat that did not load) or "showing it".
#   - "cannot reach acpmux" and put-session refusals, by hour.
#   - the daemon: each chat's last turn (`cmux agent history SESSION -n 1`) timed, 10 s at most, through the
#     NIGHTLY's own CLI.
set -uo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
last="24h" sessions_max=40
for arg in "$@"; do
  case "$arg" in
    --last=*) last="${arg#--last=}" ;;
    --sessions=*) sessions_max="${arg#--sessions=}" ;;
    *) echo "unknown argument: $arg" >&2; exit 2 ;;
  esac
done
mkdir -p artifacts
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
app=""
for a in "/Applications/cmux NIGHTLY.app" "$HOME/Applications/cmux NIGHTLY.app"; do
  [[ -f "$a/Contents/Info.plist" ]] && { app="$a"; break; }
done
{
  echo "host=$(hostname -s) user=$(id -un) macos=$(sw_vers -productVersion 2>/dev/null) last=$last"
  if [[ -n "$app" ]]; then
    echo "app=$app"
    plist="$app/Contents/Info.plist"
    [[ -f "$plist" ]] && echo "build=$(plutil -extract CFBundleVersion raw -o - "$plist" 2>/dev/null)"
    [[ -f "$plist" ]] && echo "commit=$(plutil -extract CMUXCommit raw -o - "$plist" 2>/dev/null)"
    echo "landed=$(date -u -r "$(stat -f %m "$app/Contents/Info.plist")" +%FT%TZ)"
  else
    echo "app=none"
  fi
  ps -axo pid=,user=,lstart=,command= | grep -F 'cmux NIGHTLY.app/Contents/MacOS/' | grep -v -e grep -e helper \
    | awk '{print "gui pid=" $1 " user=" $2 " started=" $3 " " $4 " " $5 " " $6 " " $7}'
  ps -axo pid=,user=,etime=,%cpu=,rss=,command= | grep -E '[a]cpmux( |$)' | cut -c1-200 | sed 's/^/acpmux /'
} >"$out/facts.txt"
cat "$out/facts.txt"
echo "chat-open-nightly: reading the unified log for $last"
/usr/bin/log show --last "$last" --style compact \
  --predicate 'subsystem == "com.cmuxterm.app.next" AND (category == "chat-open" OR category == "agent-pane.webview" OR eventMessage CONTAINS[c] "cannot reach acpmux" OR eventMessage CONTAINS[c] "put-session" OR eventMessage CONTAINS[c] "put_session")' \
  >"$out/log.txt" 2>"$out/log.err"
echo "log_lines=$(wc -l <"$out/log.txt" | tr -d ' ') log_err=$(head -c 300 "$out/log.err")"
# The daemon, through the NIGHTLY's own CLI.
cli=""
[[ -n "$app" ]] && cli=$(find "$app/Contents" -type f -name cmux -perm -u+x 2>/dev/null | head -1)
: >"$out/daemon.txt"
if [[ -n "$cli" ]]; then
  t0=$(python3 -c 'import time; print(time.time())')
  ls_json=$(perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 15 "$cli" agent ls --json 2>"$out/ls.err")
  ls_rc=$?
  t1=$(python3 -c 'import time; print(time.time())')
  echo "ls rc=$ls_rc ms=$(python3 -c "print(int(($t1-$t0)*1000))") err=$(head -c 200 "$out/ls.err" | tr '\n' ' ')" >>"$out/daemon.txt"
  printf '%s' "$ls_json" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
rows = d if isinstance(d, list) else d.get("sessions") or d.get("items") or []
for r in rows:
    sid = r.get("id") or r.get("sessionId") or r.get("session_id")
    if sid: print(sid)
' | head -"$sessions_max" >"$out/sessions.txt"
  while read -r sid; do
    t0=$(python3 -c 'import time; print(time.time())')
    perl -e '$t=shift; defined($p=fork) or die qq(fork $!); if(!$p){setpgrp; exec @ARGV or die qq(exec $ARGV[0]: $!)} $SIG{$_}=sub{kill KILL=>-$p,$p; exit 142} for qw(ALRM INT TERM HUP); alarm $t; waitpid $p,0; exit($?&127 ? 128+($?&127) : $?>>8)' 10 "$cli" agent history "$sid" -n 1 >/dev/null 2>&1
    rc=$?
    t1=$(python3 -c 'import time; print(time.time())')
    echo "history session=$sid rc=$rc ms=$(python3 -c "print(int(($t1-$t0)*1000))")" >>"$out/daemon.txt"
  done <"$out/sessions.txt"
else
  echo "cli none" >>"$out/daemon.txt"
fi
python3 - "$out" <<'PY'
import json, re, sys, collections, os
out = sys.argv[1]
facts = dict(l.split("=", 1) for l in open(f"{out}/facts.txt") if "=" in l and not l.startswith(("gui ", "acpmux ")))
lines = open(f"{out}/log.txt", errors="replace").read().splitlines()
hour = lambda l: l[:13] if re.match(r"\d{4}-\d\d-\d\d \d\d", l) else "?"
painted, notloaded, steps, late = [], 0, collections.Counter(), 0
kinds = collections.Counter()
giveup_kept, giveup_shown = collections.Counter(), collections.Counter()
unreach, putsess = collections.Counter(), collections.Counter()
other = collections.Counter()
# His opens: a chat (session=...) on screen (seen=true). Spares and New Tab pages log session=none;
# lines from before seen= existed count by session alone.
mine_painted, mine_notloaded, mine_late = [], 0, 0
his = lambda l: "session=none" not in l and "seen=false" not in l
for l in lines:
    if "chat-open painted ms=" in l:
        m = re.search(r"ms=(\d+) kind=(\w+)", l)
        if m:
            painted.append(int(m.group(1))); kinds[m.group(2)] += 1
            if his(l): mine_painted.append(int(m.group(1))); mine_late += "late=true" in l
        late += "late=true" in l
    elif "chat-open not loaded in 10s" in l:
        notloaded += 1
        mine_notloaded += his(l)
        m = re.search(r"last_step=(\w+)", l)
        steps[m.group(1) if m else "?"] += 1
    elif "did not report its first paint in sight" in l:
        (giveup_kept if "keeps its loading state" in l else giveup_shown)[hour(l)] += 1
    elif "cannot reach acpmux" in l.lower():
        unreach[hour(l)] += 1
    elif "put-session" in l or "put_session" in l:
        putsess[hour(l)] += 1
    elif "agent-pane.webview" in l:
        other[re.sub(r"\d+", "N", l.split("]", 1)[-1])[:140].strip()] += 1
def pct(xs, p):
    xs = sorted(xs); return xs[min(len(xs) - 1, int(len(xs) * p))] if xs else None
opens = len(painted) + notloaded - late  # a late paint already counted its open as not loaded
mine_opens = len(mine_painted) + mine_notloaded - mine_late
daemon = []
for l in open(f"{out}/daemon.txt"):
    m = re.match(r"history session=(\S+) rc=(\d+) ms=(\d+)", l)
    if m: daemon.append((m.group(1), int(m.group(2)), int(m.group(3))))
dms = [ms for _, rc, ms in daemon if rc == 0]
res = {
    "facts": facts,
    "chat_open": {"opens": opens, "painted": len(painted), "not_loaded_10s": notloaded, "painted_late": late,
                  "not_loaded_share": round(notloaded / opens, 3) if opens else None,
                  "p50_ms": pct(painted, .5), "p90_ms": pct(painted, .9), "max_ms": max(painted) if painted else None,
                  "kinds": kinds, "not_loaded_last_step": steps,
                  "present": bool(painted or notloaded),
                  "his": {"opens": mine_opens, "not_loaded_10s": mine_notloaded,
                          "not_loaded_share": round(mine_notloaded / mine_opens, 3) if mine_opens else None,
                          "p50_ms": pct(mine_painted, .5), "p90_ms": pct(mine_painted, .9),
                          "max_ms": max(mine_painted) if mine_painted else None}},
    "giveup": {"kept_loading": sum(giveup_kept.values()), "shown": sum(giveup_shown.values()),
               "kept_by_hour": dict(sorted(giveup_kept.items())), "shown_by_hour": dict(sorted(giveup_shown.items()))},
    "cannot_reach_acpmux": {"total": sum(unreach.values()), "by_hour": dict(sorted(unreach.items()))},
    "put_session": {"total": sum(putsess.values()), "by_hour": dict(sorted(putsess.items()))},
    "webview_other_top": other.most_common(15),
    "daemon": {"ls": open(f"{out}/daemon.txt").readline().strip(), "sessions": len(daemon),
               "ok": len(dms), "failed_or_over_10s": len(daemon) - len(dms),
               "p50_ms": pct(dms, .5), "p90_ms": pct(dms, .9), "max_ms": max(dms) if dms else None},
}
json.dump(res, open("artifacts/chat-open-nightly.json", "w"), indent=1, default=dict)
md = ["# chat-open on this Mac's NIGHTLY", "", "```", json.dumps(res, indent=1, default=dict), "```"]
open("artifacts/chat-open-nightly.md", "w").write("\n".join(md) + "\n")
print(json.dumps(res, indent=1, default=dict))
PY
