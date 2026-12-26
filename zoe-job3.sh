set -o pipefail; cd cmux-tui; T='cargo test -p acpmux --test durable_agents'
git apply -R -v ../zoe-old.patch 2>&1 | tail -2
$T own_env:: 2>&1 | grep -E "^test |test result|agent has|^error|no answer" | sed 's/FAILED/RED/;s/^error/err/;s/^/BEFORE /'
B=$(cargo build -p acpmux --bin acpmux --message-format=json 2>/dev/null | python3 -c 'import sys,json
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get("executable") and d["target"]["name"]=="acpmux": print(d["executable"])' | tail -1)
cp "$B" /tmp/zoe-old-acpmux; echo "OLD $(cksum < /tmp/zoe-old-acpmux)"
git apply -v ../zoe-old.patch 2>&1 | tail -1
F=crates/acpmux/tests/durable_agents/own_env.rs
python3 - "$F" <<'P'
import sys; p=sys.argv[1]; s=open(p).read(); a="std::fs::copy(daemon_env::bin(), &exe).unwrap();\n    daemon.exe"; assert s.count(a)==1
s=s.replace(a,'std::fs::copy("/tmp/zoe-old-acpmux", &exe).unwrap();\n    daemon.exe').replace("    std::fs::rename(&exe,",'    eprintln!("OLDHAD {before:?}");\n    std::fs::rename(&exe,'); open(p,"w").write(s)
P
echo "== after"; $T own_env:: -- --nocapture 2>&1 | grep -E "^test |test result|agent has|^error|panicked|OLDHAD|-->" ; A=$?
echo "NEW $(cksum < "$B")"
echo "== core"; cargo test -p cmux-tui-core --lib -- holder_spawn agent_start_launch shell_integration construct 2>&1 | grep -E "^test .*(FAILED|cmux_starts)|test result|^error|panicked|-->"
echo "== tui"; cargo test -p cmux-tui-lib --lib -- credential_env cmux_acp_ local_owner startup_env chat_start devices 2>&1 | grep -E "FAILED|test result|^error|panicked|-->"
echo "== acpmux lib"; cargo test -p acpmux --lib -- agent::command foreign_login nested_env grok copilot codex_pool cloud_v2 forum_hosted notify exe_swap detached 2>&1 | grep -E "FAILED|test result|^error|panicked|-->"
echo "== clippy"; cargo clippy --no-deps -p cmux-process -p acpmux -p cmux-tui-core -p cmux-tui-lib --lib --tests 2>&1 | grep -A4 -E "^(error|warning)" | grep -E -B1 -A3 "own_credentials|agent_start_launch|holder_spawn|own_env|credential_env|exe_swap|detached_spawn|notify.rs|devices/mod|shell_integration.rs" | head -40; echo DONE3
