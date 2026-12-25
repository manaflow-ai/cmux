# The base's own behaviour: its leader, its write and delete, and without the assertion this change adds.
cd cmux-tui && export CARGO_INCREMENTAL=0
echo "system $(uname -s) $(uname -r)"
C=crates/cmux-live-sync/src
cp $S/leader.base.rs $C/leader.rs; python3 $S/old.py
python3 - <<'P'
p="crates/cmux-live-sync/src/replica.rs"; L=open(p).read().split("\n"); K=[l for l in L if 'other bytes' not in l]
assert len(L)-len(K)==1; open(p,"w").write("\n".join(K))
P
cargo test --locked -p cmux-live-sync --test live --no-run 2>&1 | tail -3
bash $S/stress.sh base-without-the-new-assertion 100 4
