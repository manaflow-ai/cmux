[ -f zoe-src-only2.txt ] || { echo "NO PATCH"; exit 98; }
t() { echo "== $1"; (cd cmux-tui; cargo test -p acpmux --test durable_agents -- agent_env:: --nocapture 2>&1 | grep -vE "^ *(Compiling|Downloading|Downloaded)" | cut -c1-1200 | tail -${2:-70}); }
t changed
git apply -R zoe-src-only2.txt || { echo "UNDO FAILED"; exit 99; }
python3 - cmux-tui/crates/acpmux/tests/durable_agents/agent_env.rs <<'P'
import sys; p=sys.argv[1]; s=open(p).read()
i=s.index("/// Every name of the list, for each family."); open(p,"w").write(s[:i])
P
t base 90; echo DONE4J
