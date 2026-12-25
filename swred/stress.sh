# usage: stress.sh LABEL RUNS WIDE
bin=$(cargo test --locked -p cmux-live-sync --test live --no-run --message-format=json 2>/dev/null | python3 -c 'import json,sys
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get("executable") and d["target"]["name"]=="live": print(d["executable"])' | tail -1)
[ -x "$bin" ] || { echo "no test binary"; exit 1; }
d=$(mktemp -d); export bin d
seq $2 | xargs -P $3 -I{} sh -c '"$bin" --exact live_sync_concurrent_edits_lose_nothing > $d/{} 2>&1; echo $? > $d/{}.rc'
echo "STRESS $1: $2 runs, red $(cat $d/*.rc | grep -vc '^0$')"
grep -lv '^0$' $d/*.rc | while read f; do grep -hE "lost edits|not converged|saved|concurrent:" ${f%.rc} | cut -c1-260; done | head -40
