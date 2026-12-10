#!/usr/bin/env bash
# Where a warm `scripts/reload.sh --tag T --no-global-cli-links` spends its time outside compile/link/sign: the
# dev-loop-ceiling startup_loop names that time only by executable ("Python 12.6 s, git 4.1 s, grep 3.2 s").
# One untimed warm build, then ROUNDS rounds of the startup loop's edit (one line in AppDelegate.swift) and a reload with
#   - shims for python3, bash, git, grep, bun, node, swift and xcodebuild on PATH, each logging its start, end, depth
#     (nested shim calls) and argv, so a script's time is named by the script, not by "Python";
#   - an xtrace of reload.sh itself (PS4 with EPOCHREALTIME), so its own lines' wall time is named by file:line.
# Prints the top outermost calls and the top reload.sh lines per round; files land in OUT.
#
#   scripts/dev/reload-overhead-trace.sh OUT [ROUNDS]
set -uo pipefail
out="${1:?usage: reload-overhead-trace.sh OUT [ROUNDS]}"
rounds="${2:-2}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
mkdir -p "$out"
out="$(cd "$out" && pwd)"
tag="dlc-trace"
edit="$root/Packages/macOS/CmuxNext/Sources/CmuxNextApp/AppDelegate.swift"
anchor='defer { DebugTimings.markLaunch("did_finish_launching_end") }'
grep -qF "$anchor" "$edit" || { echo "anchor not in $edit" >&2; exit 1; }
cp "$edit" "$out/AppDelegate.swift.orig"
restore() { cp "$out/AppDelegate.swift.orig" "$edit"; }
trap restore EXIT

bash5=""
for b in /opt/homebrew/bin/bash /usr/local/bin/bash; do
  [[ -x "$b" ]] && "$b" -c '[[ -n ${EPOCHREALTIME:-} ]]' 2>/dev/null && { bash5="$b"; break; }
done
echo "trace: bash with EPOCHREALTIME: ${bash5:-none}; host $(hostname -s); $(sw_vers -productVersion 2>/dev/null)"

shims="$out/shims"
mkdir -p "$shims"
clean_path="$PATH"
for cmd in python3 bash git grep bun node swift xcodebuild; do
  real="$(PATH="$clean_path" command -v "$cmd" || true)"
  [[ -n "$real" ]] || continue
  if [[ -n "$bash5" ]]; then
    cat >"$shims/$cmd" <<EOF
#!$bash5
s=\$EPOCHREALTIME; d=\${RTRACE_DEPTH:-0}; export RTRACE_DEPTH=\$((d + 1))
"$real" "\$@"; rc=\$?
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "\$s" "\$EPOCHREALTIME" "\$d" "$cmd" "\$rc" "\${PWD##*/} :: \$*" | tr -d '\r' | cut -c1-400 >>"\$RTRACE_LOG"
exit \$rc
EOF
  else
    cat >"$shims/$cmd" <<EOF
#!/bin/bash
s=\$(perl -MTime::HiRes=time -e 'printf "%.6f",time'); d=\${RTRACE_DEPTH:-0}; export RTRACE_DEPTH=\$((d + 1))
"$real" "\$@"; rc=\$?
e=\$(perl -MTime::HiRes=time -e 'printf "%.6f",time')
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "\$s" "\$e" "\$d" "$cmd" "\$rc" "\${PWD##*/} :: \$*" | cut -c1-400 >>"\$RTRACE_LOG"
exit \$rc
EOF
  fi
  chmod +x "$shims/$cmd"
done

cd "$root" || exit 1
echo "trace: warm build (untimed)"
t=$(date +%s)
scripts/reload.sh --tag "$tag" --no-global-cli-links >"$out/warm.out" 2>&1 || { tail -40 "$out/warm.out"; exit 1; }
echo "trace: warm build $(( $(date +%s) - t )) s"

for r in $(seq 1 "$rounds"); do
  restore
  python3 - "$edit" "$anchor" "$r" <<'PY'
import re, sys
path, anchor, n = sys.argv[1:]
text = open(path).read()
indent = re.search(r"^([ \t]*)" + re.escape(anchor), text, re.M).group(1)
open(path, "w").write(text.replace(anchor + "\n", anchor + "\n" + '%sDebugTimings.markLaunch("app.dlc_trace_%s")\n' % (indent, n), 1))
PY
  log="$out/r$r.calls.tsv"; xt="$out/r$r.xtrace"
  : >"$log"
  t0=$(python3 -c 'import time; print(time.time())')
  if [[ -n "$bash5" ]]; then
    ps4='+${EPOCHREALTIME} ${BASH_SOURCE[0]##*/}:${LINENO} '  # bash32-parse: ok (the PS4 of "$bash5" -x below)
    ( exec 9>"$xt"; RTRACE_LOG="$log" BASH_XTRACEFD=9 PS4="$ps4" PATH="$shims:$PATH" \
        "$bash5" -x scripts/reload.sh --tag "$tag" --no-global-cli-links >"$out/r$r.out" 2>&1 )
  else
    ( RTRACE_LOG="$log" PATH="$shims:$PATH" scripts/reload.sh --tag "$tag" --no-global-cli-links >"$out/r$r.out" 2>&1 )
  fi
  rc=$?
  t1=$(python3 -c 'import time; print(time.time())')
  echo "trace: round $r reload exit $rc in $(python3 -c "print(round($t1 - $t0, 1))") s"
  python3 - "$log" "$xt" "$t0" "$t1" <<'PY'
import collections, os, re, sys
log, xt, t0, t1 = sys.argv[1], sys.argv[2], float(sys.argv[3]), float(sys.argv[4])
rows = []
for line in open(log, errors="replace"):
    p = line.rstrip("\n").split("\t")
    if len(p) < 6:
        continue
    try:
        rows.append((float(p[0]), float(p[1]), int(p[2]), p[3], p[4], p[5]))
    except ValueError:
        pass
top = [r for r in rows if r[2] == 0]
print("  outermost calls: %d, %.1f s summed (round %.1f s)" % (len(top), sum(r[1] - r[0] for r in top), t1 - t0))
by = collections.defaultdict(lambda: [0.0, 0])
for s, e, d, cmd, rc, argv in top:
    words = argv.split(" :: ", 1)[-1].split()
    key = cmd
    if cmd in ("python3", "bash", "node", "bun") and words:
        w = "-c" if "-c" in words[:2] else next((x for x in words if not x.startswith("-")), words[0])
        key = "%s %s" % (cmd, os.path.basename(w))
    elif cmd == "git" and words:
        key = "git " + next((x for x in words if not x.startswith("-") and "=" not in x), words[0])
    by[key][0] += e - s
    by[key][1] += 1
for k, (ms, n) in sorted(by.items(), key=lambda kv: -kv[1][0])[:30]:
    print("  %7.2f s  x%-4d %s" % (ms, n, k))
print("  slowest single outermost calls:")
for s, e, d, cmd, rc, argv in sorted(top, key=lambda r: r[0] - r[1])[:15]:
    print("  %7.2f s  @%6.1f  %s rc=%s %s" % (e - s, s - t0, cmd, rc, argv[:220]))
if os.path.exists(xt) and os.path.getsize(xt):
    pat = re.compile(r"^\++(\d+\.\d+) (\S+?):(\d+) (.*)$")
    ev = []
    for line in open(xt, errors="replace"):
        m = pat.match(line)
        if m and line.startswith("+") and not line.startswith("++"):
            ev.append((float(m.group(1)), m.group(2), int(m.group(3)), m.group(4)[:160]))
    ev.append((t1, "end", 0, ""))
    lines = collections.defaultdict(lambda: [0.0, 0, ""])
    for (a, f, n, txt), (b, *_r) in zip(ev, ev[1:]):
        k = "%s:%d" % (f, n)
        lines[k][0] += b - a
        lines[k][1] += 1
        lines[k][2] = lines[k][2] or txt
    print("  reload.sh top-level lines by wall time (includes children):")
    for k, (sec, n, txt) in sorted(lines.items(), key=lambda kv: -kv[1][0])[:30]:
        print("  %7.2f s  x%-4d %-28s %s" % (sec, n, k, txt))
PY
done
