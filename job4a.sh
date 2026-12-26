set -o pipefail; cd cmux-tui; T='cargo test -p acpmux --test durable_agents'; K='^test |test result|agent has|^error|no answer|panicked|OLDHAD|-->'
git apply -R -v ../zoe-old.patch 2>&1 | tail -2
$T agent_env:: 2>&1 | grep -E "$K" | sed 's/FAILED/RED/;s/^error/err/;s/panicked/stopped/;s/^/BEFORE /'
B=$(cargo build -p acpmux --bin acpmux --message-format=json 2>/dev/null | python3 -c 'import sys,json
for l in sys.stdin:
    try: d=json.loads(l)
    except ValueError: continue
    if d.get("executable") and d["target"]["name"]=="acpmux": print(d["executable"])' | tail -1)
cp "$B" /tmp/zoe-old-acpmux; echo "OLD $(cksum < /tmp/zoe-old-acpmux)"
git apply -v ../zoe-old.patch 2>&1 | tail -1
python3 - crates/acpmux/tests/durable_agents/agent_env.rs <<'P'
import sys; p=sys.argv[1]; s=open(p).read(); a="std::fs::copy(daemon_env::bin(), &exe).unwrap();\n    daemon.exe"; assert s.count(a)==1
s=s.replace(a,'std::fs::copy("/tmp/zoe-old-acpmux", &exe).unwrap();\n    daemon.exe').replace("    std::fs::rename(&exe,",'    eprintln!("OLDHAD {before:?}");\n    std::fs::rename(&exe,'); open(p,"w").write(s)
P
echo "== after"; $T agent_env:: -- --nocapture 2>&1 | grep -E "$K"
echo "NEW $(cksum < "$B")"
echo "== acpmux lib"; cargo test -p acpmux --lib -- hand:: agent::command foreign_login nested_env grok copilot codex_pool cloud_v2 forum_hosted notify exe_swap detached 2>&1 | grep -E "FAILED|cmuxs_own|test result|^error|panicked|-->"
echo "== credential tests"; $T credential_restart:: 2>&1 | grep -E "FAILED|test result|^error|panicked"
echo "== clippy"; cargo clippy --no-deps -p cmux-process -p acpmux --lib --tests 2>&1 | grep -A4 -E "^(error|warning)" | grep -E -B1 -A3 "agent_env|exe_swap|detached_spawn|notify.rs|hand/exec|agent/command.rs" | head -40; echo DONE4A
