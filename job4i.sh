[ -f zoe-src-only2.txt ] || { echo "NO PATCH"; exit 98; }
t() { echo "== $1"; (cd cmux-tui; cargo test -p acpmux --test durable_agents -- agent_env::agents_reach --nocapture 2>&1 | sed -n '/^running/,$p' | cut -c1-1500 | tail -60); }
t changed
git apply -R zoe-src-only2.txt || { echo "UNDO FAILED"; exit 99; }
python3 - cmux-tui/crates/acpmux/tests/durable_agents/agent_env.rs <<'P'
import sys; p=sys.argv[1]; s=open(p).read(); a='none_of_ours("the daemon has it", harness, &seen(&daemon, &[], harness));'; assert s.count(a)==1
i=s.index("/// Every name of the list, for each family."); s=s[:i].replace(a,"seen(&daemon, &[], harness);"); open(p,"w").write(s)
P
t base; echo DONE4I
