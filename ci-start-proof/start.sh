B=$1; H=$(mktemp -d ${2}/h.XXXX); export HOME=$H XDG_STATE_HOME=$H/s XDG_CONFIG_HOME=$H/c XDG_DATA_HOME=$H/d XDG_CACHE_HOME=$H/ca SHELL=/bin/sh; unset XDG_RUNTIME_DIR ACPMUX_HOME CMUX_SOCKET CMUX_SESSION TMUX; K="--socket $H/m.sock"
t(){ echo "--- $*"; perl -e 'alarm 45; exec @ARGV' "$@" 2>&1 | head -${N:-6} | cut -c1-300; }
for b in cmux-tui cmux-tui-hook cmux-tui-host cmux-tui-acpmux cmux-tui-app-host cmux-tui-browser-host cmux-tui-cloud-server cmux-tui-holder cmux-tui-launch-preread cmux-tui-rd; do [ -x $B/$b ] && echo "$b: $(perl -e 'alarm 10; exec @ARGV' $B/$b --version 2>&1 </dev/null | head -1 | cut -c1-120)"; done
python3 - $B/cmux-tui <<'PY'
import subprocess,sys,time
r=[]
for _ in range(21):
    s=time.perf_counter(); subprocess.run([sys.argv[1],'--version'],capture_output=True); r.append((time.perf_counter()-s)*1000)
r=sorted(r[1:]); print('version call: median %.1f ms, fastest %.1f ms'%(r[10],r[0]))
PY
cd $H; t $B/cmux-tui daemon ensure --session smk $K
t $B/cmux-tui daemon status --session smk $K
N=3 t $B/cmux-tui $K --json workspace create --name smk
N=3 t $B/cmux-tui $K --json terminal list
T=$($B/cmux-tui $K --json terminal list 2>/dev/null | grep -oE '(term|terminal)_[A-Za-z0-9]+' | head -1); echo "terminal=$T"
t $B/cmux-tui $K terminal $T run --timeout 20s -- echo smk-$((40+2))
N=8 t $B/cmux-tui $K terminal $T screen read
P=$(pgrep -f "$H/m.sock" | head -1); echo "daemon pid $P"; echo "rss vsz kB: $(ps -o rss=,vsz= -p $P 2>/dev/null)"; [ "$(uname)" = Darwin ] && footprint -p $P 2>/dev/null | grep -m1 -i footprint; echo threads; [ -d /proc/$P ] && ls /proc/$P/task | wc -l || ps -M -p $P 2>/dev/null | wc -l
t $B/cmux-tui daemon stop --session smk $K --end-terminals
echo "--- acpmux daemon run"; $B/cmux-tui-acpmux daemon run > $H/r.log 2>&1 & A=$!; sleep 9; N=4 t $B/cmux-tui-acpmux daemon status; [ -d /proc/$A ] && ls /proc/$A/task | wc -l || ps -M -p $A | wc -l; t $B/cmux-tui-acpmux daemon shutdown --end-agents; wait $A; echo "acpmux rc $?"
sleep 1; echo "left: $(pgrep -f $H | wc -l)"
